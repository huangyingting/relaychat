package io.relaychat.app

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build

/**
 * Zero-Google-Play Android [JobService] providing periodic background wake sync
 * and immediate UnifiedPush wake handling when the UI Activity is killed (#8).
 */
class RelayChatBackgroundSyncService : JobService() {
    companion object {
        private const val JOB_PERIODIC_ID = 42081
        private const val JOB_IMMEDIATE_ID = 42082

        fun schedulePeriodic(context: Context) {
            val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && js.getPendingJob(JOB_PERIODIC_ID) != null) {
                return
            }
            val comp = ComponentName(context, RelayChatBackgroundSyncService::class.java)
            val builder = JobInfo.Builder(JOB_PERIODIC_ID, comp)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setPersisted(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                // 30-minute interval with 10-minute Doze flex window lets Android coalesce
                // radio wakeups with OS maintenance windows (~50% fewer standby radio ramps).
                builder.setPeriodic(30L * 60L * 1000L, 10L * 60L * 1000L)
            } else {
                builder.setPeriodic(30L * 60L * 1000L)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                builder.setRequiresBatteryNotLow(true)
            }
            runCatching { js.schedule(builder.build()) }
        }

        fun scheduleImmediate(context: Context) {
            val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler ?: return
            val comp = ComponentName(context, RelayChatBackgroundSyncService::class.java)
            val builder = JobInfo.Builder(JOB_IMMEDIATE_ID, comp)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // Android 12+ forbids combining setExpedited(true) with setOverrideDeadline(...)
                builder.setExpedited(true)
            } else {
                builder.setOverrideDeadline(5_000L)
            }
            runCatching { js.schedule(builder.build()) }
        }
    }

    override fun onStartJob(params: JobParameters?): Boolean {
        val listener = RelayChatUnifiedPushReceiver.onWakeMessage
        if (listener != null) {
            listener.invoke()
        } else {
            // Headless wake when UI Activity is killed: mark pending wake sync for next start.
            runCatching {
                getSharedPreferences("relaychat_unifiedpush", Context.MODE_PRIVATE)
                    .edit()
                    .putLong("pending_wake_ts", System.currentTimeMillis())
                    .apply()
            }
        }
        jobFinished(params, false)
        return false
    }

    override fun onStopJob(params: JobParameters?): Boolean = false
}
