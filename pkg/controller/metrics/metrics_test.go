package metrics

import (
	"fmt"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	dto "github.com/prometheus/client_model/go"
	log "github.com/sirupsen/logrus"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	hivev1 "github.com/openshift/hive/apis/hive/v1"
	"github.com/openshift/hive/pkg/constants"
	controllerutils "github.com/openshift/hive/pkg/controller/utils"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func TestClusterAccumulator(t *testing.T) {
	tenDaysAgo := metav1.Time{Time: time.Now().Add(-10 * 24 * time.Hour)}
	tenHoursAgo := metav1.Time{Time: time.Now().Add(-10 * time.Hour)}
	threeHoursAgo := metav1.Time{Time: time.Now().Add(-3 * time.Hour)}
	ninetyMinsAgo := metav1.Time{Time: time.Now().Add(-90 * time.Minute)}
	tenMinsAgo := metav1.Time{Time: time.Now().Add(-10 * time.Minute)}
	fiveMinsAgo := metav1.Time{Time: time.Now().Add(-5 * time.Minute)}

	clusters := []hivev1.ClusterDeployment{
		// Four managed clusters successfully installed:
		testClusterDeployment("i1", "managed", tenDaysAgo, true),
		testClusterDeployment("i2", "managed", tenDaysAgo, true),
		testClusterDeploymentWithPowerState("i3", "managed", threeHoursAgo, true, hivev1.ClusterPowerStateHibernating),
		testClusterDeploymentWithPowerState("i4", "managed", threeHoursAgo, true, hivev1.ClusterPowerStateHibernating),

		// Expect three managed clusters still installing within normal timeframe:
		testClusterDeploymentWithConditions("a", "managed", fiveMinsAgo, false,
			[]hivev1.ClusterDeploymentConditionType{
				hivev1.RequirementsMetCondition,
			}),
		testClusterDeploymentWithConditions("b", "managed", fiveMinsAgo, false,
			[]hivev1.ClusterDeploymentConditionType{
				hivev1.RequirementsMetCondition,
				hivev1.ControlPlaneCertificateNotFoundCondition,
			}),
		testClusterDeploymentWithConditions("b1", "managed", fiveMinsAgo, false,
			[]hivev1.ClusterDeploymentConditionType{
				hivev1.InstallLaunchErrorCondition,
			}),
		testClusterDeploymentWithConditions("b2", "managed", tenDaysAgo, true,
			[]hivev1.ClusterDeploymentConditionType{
				hivev1.ClusterHibernatingCondition,
			}),
		testClusterDeployment("c", "managed", tenMinsAgo, false),

		// One managed cluster installing between 1h and 2h:
		testClusterDeployment("c1", "managed", ninetyMinsAgo, false),

		// Expect two managed clusters still installing over 2h:
		testClusterDeploymentWithConditions("d", "managed", threeHoursAgo, false,
			[]hivev1.ClusterDeploymentConditionType{
				hivev1.IngressCertificateNotFoundCondition,
			}),
		testClusterDeployment("e", "managed", threeHoursAgo, false),

		// Expect one managed cluster also installing over 8h:
		testClusterDeployment("f", "managed", tenHoursAgo, false),

		// Expect one managed cluster also installing over 72h:
		testClusterDeployment("g", "managed", tenDaysAgo, false),

		// Expect a few unmanaged clusters to test different types as well:
		testClusterDeployment("unmanaged1", "unmanaged", tenDaysAgo, true),
		testClusterDeployment("unmanaged1", "unmanaged", fiveMinsAgo, false),
		testClusterDeployment("unmanaged1", "unmanaged", threeHoursAgo, false),
		testClusterDeployment("unmanaged1", "unmanaged", tenDaysAgo, false),

		// One cluster being deleted:
		testDeletedClusterDeployment("unmanaged1", "unmanaged", tenDaysAgo, threeHoursAgo, true),
	}

	accumulator, _ := newClusterAccumulator(infinity, []string{"0h", "1h", "2h", "8h", "24h", "72h"})
	for _, cd := range clusters {
		accumulator.processCluster(&cd)
	}

	assert.Equal(t, 12, accumulator.total["unspecified"]["managed"])
	assert.Equal(t, 2, accumulator.total["Hibernating"]["managed"])
	assert.Equal(t, 5, accumulator.installed["managed"])
	assert.Equal(t, 9, accumulator.uninstalled["0h"]["managed"])
	assert.Equal(t, 5, accumulator.uninstalled["1h"]["managed"])
	assert.Equal(t, 4, accumulator.uninstalled["2h"]["managed"])
	assert.Equal(t, 2, accumulator.uninstalled["8h"]["managed"])
	assert.Equal(t, 1, accumulator.uninstalled["24h"]["managed"])
	assert.Equal(t, 1, accumulator.uninstalled["72h"]["managed"])

	assert.Equal(t, 5, accumulator.total["unspecified"]["unmanaged"])
	assert.Equal(t, 2, accumulator.installed["unmanaged"])
	assert.Equal(t, 3, accumulator.uninstalled["0h"]["unmanaged"])
	assert.Equal(t, 2, accumulator.uninstalled["1h"]["unmanaged"])
	assert.Equal(t, 2, accumulator.uninstalled["2h"]["unmanaged"])
	assert.Equal(t, 1, accumulator.uninstalled["8h"]["unmanaged"])
	assert.Equal(t, 1, accumulator.uninstalled["24h"]["unmanaged"])
	assert.Equal(t, 1, accumulator.uninstalled["72h"]["unmanaged"])

	assert.Equal(t, 1, accumulator.deprovisioning["0h"]["unmanaged"])
	assert.Equal(t, 1, accumulator.deprovisioning["1h"]["unmanaged"])
	assert.Equal(t, 1, accumulator.deprovisioning["2h"]["unmanaged"])
	assert.Equal(t, 0, accumulator.deprovisioning["8h"]["unmanaged"])
	// Code should clear the metric for any known type, even if there
	// are no deprovisioning clusters of that type right now:
	assert.Equal(t, 0, accumulator.deprovisioning["0h"]["managed"])

	assert.Equal(t, 2, accumulator.conditions[hivev1.RequirementsMetCondition]["managed"])
	assert.Equal(t, 1, accumulator.conditions[hivev1.ControlPlaneCertificateNotFoundCondition]["managed"])
	assert.Equal(t, 1, accumulator.conditions[hivev1.IngressCertificateNotFoundCondition]["managed"])
	assert.Equal(t, 1, accumulator.conditions[hivev1.ClusterHibernatingCondition]["managed"])

	// Also test with a cluster age filter:
	accumulator, _ = newClusterAccumulator("8h", []string{"0h", "1h", "2h", "8h", "24h", "72h"})
	for _, cd := range clusters {
		accumulator.processCluster(&cd)
	}
	assert.Equal(t, 7, accumulator.total["unspecified"]["managed"])
	assert.Equal(t, 2, accumulator.total["Hibernating"]["managed"])
	assert.Equal(t, 2, accumulator.installed["managed"])
	assert.Equal(t, 7, accumulator.uninstalled["0h"]["managed"])
	assert.Equal(t, 3, accumulator.uninstalled["1h"]["managed"])
	assert.Equal(t, 2, accumulator.uninstalled["2h"]["managed"])
	assert.Equal(t, 0, accumulator.uninstalled["8h"]["managed"])
	assert.Equal(t, 0, accumulator.uninstalled["24h"]["managed"])
	assert.Equal(t, 0, accumulator.uninstalled["72h"]["managed"])
}

func TestInstallJobs(t *testing.T) {
	oneHourAgo := &metav1.Time{Time: time.Now().Add(-1 * time.Hour)}
	fiveMinsAgo := &metav1.Time{Time: time.Now().Add(-5 * time.Minute)}
	jobs := []batchv1.Job{
		{
			Status: batchv1.JobStatus{
				StartTime:      oneHourAgo,
				CompletionTime: fiveMinsAgo,
				Succeeded:      1,
			},
		},
		{
			// Job that hasn't finished:
			Status: batchv1.JobStatus{
				StartTime: oneHourAgo,
			},
		},
		{
			// Job that hasn't finished:
			Status: batchv1.JobStatus{
				StartTime: fiveMinsAgo,
			},
		},
		{
			// Job that has failed:
			Status: batchv1.JobStatus{
				StartTime:      oneHourAgo,
				CompletionTime: fiveMinsAgo,
				Failed:         1,
			},
		},
	}
	running, succeeded, failed := processJobs(jobs)
	assert.Equal(t, 2, running[constants.MetricLabelDefaultValue])
	assert.Equal(t, 1, succeeded[constants.MetricLabelDefaultValue])
	assert.Equal(t, 1, failed[constants.MetricLabelDefaultValue])
}

func testClusterDeployment(name, clusterType string, created metav1.Time, installed bool) hivev1.ClusterDeployment {
	return hivev1.ClusterDeployment{
		ObjectMeta: metav1.ObjectMeta{
			Name:              name,
			CreationTimestamp: created,
			Labels:            map[string]string{hivev1.HiveClusterTypeLabel: clusterType},
		},
		Spec: hivev1.ClusterDeploymentSpec{
			Installed: installed,
		},
	}
}

func testClusterDeploymentWithPowerState(name, clusterType string, created metav1.Time, installed bool, powerState hivev1.ClusterPowerState) hivev1.ClusterDeployment {
	cd := testClusterDeployment(name, clusterType, created, installed)
	cd.Status.PowerState = powerState
	return cd
}

func testDeletedClusterDeployment(name, clusterType string, created metav1.Time, deleted metav1.Time, installed bool) hivev1.ClusterDeployment {
	cd := testClusterDeployment(name, clusterType, created, installed)
	cd.ObjectMeta.DeletionTimestamp = &deleted
	return cd
}

func testClusterDeploymentWithConditions(name, clusterType string, created metav1.Time, installed bool,
	conditions []hivev1.ClusterDeploymentConditionType) hivev1.ClusterDeployment {

	cd := testClusterDeployment(name, clusterType, created, installed)
	for _, c := range conditions {
		if controllerutils.IsConditionWithPositivePolarity(c) {
			cd.Status.Conditions = controllerutils.SetClusterDeploymentCondition(
				cd.Status.Conditions,
				c,
				corev1.ConditionFalse,
				"NobodyCares",
				"Really.",
				controllerutils.UpdateConditionNever)
		} else {
			cd.Status.Conditions = controllerutils.SetClusterDeploymentCondition(
				cd.Status.Conditions,
				c,
				corev1.ConditionTrue,
				"NobodyCares",
				"Really.",
				controllerutils.UpdateConditionNever)
		}
	}
	return cd

}

// collectHistogramOutcomes gathers all recorded outcome label values and their
// sample counts from metricControllerReconcileTime.
func collectHistogramOutcomes(t *testing.T) map[string]uint64 {
	t.Helper()
	ch := make(chan prometheus.Metric, 100)
	metricControllerReconcileTime.Collect(ch)
	close(ch)

	outcomes := map[string]uint64{}
	for m := range ch {
		pb := &dto.Metric{}
		require.NoError(t, m.Write(pb))
		var outcome string
		for _, l := range pb.GetLabel() {
			if l.GetName() == "outcome" {
				outcome = l.GetValue()
			}
		}
		if pb.GetHistogram() != nil {
			outcomes[outcome] = pb.GetHistogram().GetSampleCount()
		}
	}
	return outcomes
}

// TestReconcileObserverDefaultOutcome proves that a ReconcileObserver which
// never calls SetOutcome reports outcome="unspecified". This is the core of
// OCPBUGS-85807: most controllers never call SetOutcome, so the metric label
// is useless for dashboards.
func TestReconcileObserverDefaultOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("test-controller", logger)
	// Simulate what 19 of 21 controllers do: never call SetOutcome
	ro.ObserveControllerReconcileTime()

	outcomes := collectHistogramOutcomes(t)

	// BUG REPRODUCTION: outcome is always "unspecified" when SetOutcome is not called
	assert.Equal(t, uint64(1), outcomes["unspecified"],
		"without SetOutcome, outcome should be 'unspecified' — this proves OCPBUGS-85807")
	assert.NotContains(t, outcomes, "no-op",
		"no-op should not appear without explicit SetOutcome call")
	assert.NotContains(t, outcomes, "error",
		"error should not appear without explicit SetOutcome call")
}

// TestReconcileObserverSetOutcome proves that SetOutcome correctly changes the
// recorded label value. This confirms the mechanism works — controllers just
// need to use it.
func TestReconcileObserverSetOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)

	// Simulate what clustersync does: explicitly set outcome
	ro := NewReconcileObserver("test-controller-with-outcome", logger)
	ro.SetOutcome(ReconcileOutcomeNoOp)
	ro.ObserveControllerReconcileTime()

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["no-op"],
		"SetOutcome(no-op) should record outcome='no-op'")
	assert.NotContains(t, outcomes, "unspecified",
		"'unspecified' should not appear when SetOutcome was called")
}

// TestReconcileObserverMultipleOutcomes verifies that different outcomes
// produce distinct histogram series (important for cardinality).
func TestReconcileObserverMultipleOutcomes(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)

	// Record one "no-op" and two "full-sync" observations
	ro1 := NewReconcileObserver("multi-controller", logger)
	ro1.SetOutcome(ReconcileOutcomeNoOp)
	ro1.ObserveControllerReconcileTime()

	ro2 := NewReconcileObserver("multi-controller", logger)
	ro2.SetOutcome(ReconcileOutcomeFullSync)
	ro2.ObserveControllerReconcileTime()

	ro3 := NewReconcileObserver("multi-controller", logger)
	ro3.SetOutcome(ReconcileOutcomeFullSync)
	ro3.ObserveControllerReconcileTime()

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["no-op"])
	assert.Equal(t, uint64(2), outcomes["full-sync"])
	assert.NotContains(t, outcomes, "unspecified",
		"no observation should fall through to unspecified")
}

// TestReconcileObserverLastOutcomeWins verifies that calling SetOutcome
// multiple times uses the last value (relevant for controllers that refine
// outcome as they progress through reconcile logic).
func TestReconcileObserverLastOutcomeWins(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("override-controller", logger)
	ro.SetOutcome(ReconcileOutcomeNoOp)
	ro.SetOutcome(ReconcileOutcomeFullSync) // override
	ro.ObserveControllerReconcileTime()

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["full-sync"],
		"last SetOutcome call should win")
	assert.NotContains(t, outcomes, "no-op",
		"overridden outcome should not appear")
}

// TestObserveWithErrorSetsErrorOutcome verifies that
// ObserveControllerReconcileTimeWithError sets outcome="error" when the
// returned error is non-nil and no explicit SetOutcome was called.
func TestObserveWithErrorSetsErrorOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("err-controller", logger)
	retErr := fmt.Errorf("something failed")
	ro.ObserveControllerReconcileTimeWithError(&retErr)

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["error"],
		"non-nil error should produce outcome='error'")
	assert.NotContains(t, outcomes, "unspecified")
}

// TestObserveWithNilErrorSetsSuccessOutcome verifies that
// ObserveControllerReconcileTimeWithError sets outcome="success" when the
// returned error is nil and no explicit SetOutcome was called.
func TestObserveWithNilErrorSetsSuccessOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("ok-controller", logger)
	var retErr error
	ro.ObserveControllerReconcileTimeWithError(&retErr)

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["success"],
		"nil error should produce outcome='success'")
	assert.NotContains(t, outcomes, "unspecified")
}

// TestObserveWithErrorOverridesExplicitOutcome verifies that a non-nil error
// always produces outcome="error", even when SetOutcome was called explicitly.
// This prevents errors from being hidden behind content-path labels like
// "no-op" or "full-sync" on SLO dashboards.
func TestObserveWithErrorOverridesExplicitOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("explicit-controller", logger)
	ro.SetOutcome(ReconcileOutcomeNoOp)
	retErr := fmt.Errorf("something failed")
	ro.ObserveControllerReconcileTimeWithError(&retErr)

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["error"],
		"error must always win over explicit SetOutcome for SLO visibility")
	assert.NotContains(t, outcomes, "no-op",
		"explicit outcome should be overridden by error")
}

// TestObserveWithNilErrorPreservesExplicitOutcome verifies that explicit
// SetOutcome is preserved when the reconcile succeeds (nil error).
func TestObserveWithNilErrorPreservesExplicitOutcome(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)
	ro := NewReconcileObserver("explicit-ok-controller", logger)
	ro.SetOutcome(ReconcileOutcomeFullSync)
	var retErr error
	ro.ObserveControllerReconcileTimeWithError(&retErr)

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["full-sync"],
		"explicit outcome should be preserved on success")
	assert.NotContains(t, outcomes, "success")
}

// TestObserveWithPanicRecordsError verifies that a panic inside a function
// deferring ObserveControllerReconcileTimeWithError records outcome="error"
// and re-panics so controller-runtime's recovery still fires.
func TestObserveWithPanicRecordsError(t *testing.T) {
	metricControllerReconcileTime.Reset()

	logger := log.WithField("test", true)

	assert.Panics(t, func() {
		ro := NewReconcileObserver("panic-controller", logger)
		var retErr error
		defer ro.ObserveControllerReconcileTimeWithError(&retErr)
		panic("simulated reconcile panic")
	}, "should re-panic after recording metric")

	outcomes := collectHistogramOutcomes(t)

	assert.Equal(t, uint64(1), outcomes["error"],
		"panic should be recorded as outcome='error'")
	assert.NotContains(t, outcomes, "success",
		"panic must not be recorded as success")
}
