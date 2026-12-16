package pw.idrug.connections.home

import android.content.Context
import android.content.SharedPreferences
import java.io.Closeable
import java.io.IOException
import pw.idrug.connections.engine.data.network.ProbeNetworkUnavailable
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.network.LatencyResult
import pw.idrug.connections.engine.data.network.LatencyTester
import pw.idrug.connections.connection.ProfileIdentityReferences

data class LatencyTestSnapshot(
    val results: Map<String, LatencyResult> = emptyMap(),
    val activeTests: Set<String> = emptySet(),
    val sweep: LatencySweepUiState? = null
)

sealed interface LatencyTestEvent {
    data class Completed(val working: Int, val unavailable: Int) : LatencyTestEvent
    data class Cancelled(val completed: Int, val total: Int) : LatencyTestEvent
    data object NetworkUnavailable : LatencyTestEvent
    data object BackgroundStartFailed : LatencyTestEvent
}

/**
 * Application-owned latency state. Tests no longer belong to an Activity/ViewModel lifecycle,
 * so a foreground latency sweep can continue while the UI is stopped or recreated.
 */
class LatencyTestCoordinator(context: Context) : Closeable {
    private val appContext = context.applicationContext
    private val profileStore = pw.idrug.connections.connection.ConnectionProfileStore(appContext)
    private val preferences = appContext.getSharedPreferences(UI_PREFERENCES, Context.MODE_PRIVATE)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var sweepJob: Job? = null
    private val singleJobs = mutableMapOf<String, Job>()

    private val _state = MutableStateFlow(
        LatencyTestSnapshot(
            results = decodePersistedLatencyResults(
                preferences.getStringSet(KEY_LATENCY_RESULTS, emptySet()).orEmpty()
            )
        )
    )
    val state: StateFlow<LatencyTestSnapshot> = _state.asStateFlow()

    private val resultsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == KEY_LATENCY_RESULTS) {
            val persisted = decodePersistedLatencyResults(preferences.getStringSet(KEY_LATENCY_RESULTS, emptySet()).orEmpty())
            _state.update { current -> if (current.results == persisted) current else current.copy(results = persisted) }
        }
    }

    init { preferences.registerOnSharedPreferenceChangeListener(resultsListener) }

    private val _events = MutableSharedFlow<LatencyTestEvent>(extraBufferCapacity = 4)
    val events: SharedFlow<LatencyTestEvent> = _events.asSharedFlow()

    fun testConfiguration(configuration: ProxyConfiguration): Boolean {
        if (profileStore.isConfigurationBlocked(configuration.id)) return false
        val id = configuration.id.toString()
        if (id in _state.value.activeTests || singleJobs[id]?.isActive == true ||
            (sweepJob?.isActive == true && id in _state.value.sweep?.configurationIds.orEmpty())) return false

        _state.update { current ->
            current.copy(activeTests = current.activeTests + id)
        }
        lateinit var testJob: Job
        testJob = scope.launch(start = CoroutineStart.LAZY) {
            try {
                LatencyTester.testAll(listOf(configuration)).collect { (_, result) -> publishResult(id, result) }
            } catch (_: ProbeNetworkUnavailable) {
                _events.emit(LatencyTestEvent.NetworkUnavailable)
            } catch (_: IOException) {
                _events.emit(LatencyTestEvent.BackgroundStartFailed)
            } finally {
                if (singleJobs[id] === testJob) {
                    singleJobs.remove(id)
                    clearActiveTests(setOf(id))
                    persistResults()
                }
            }
        }
        singleJobs[id] = testJob
        testJob.start()
        return true
    }

    fun testAll(configurations: List<ProxyConfiguration>): Boolean {
        if (sweepJob?.isActive == true || singleJobs.values.any { it.isActive } || _state.value.activeTests.isNotEmpty()) return false
        val distinctConfigurations = configurations.distinctBy { it.id }
            .filterNot { profileStore.isConfigurationBlocked(it.id) }
        if (distinctConfigurations.isEmpty()) return false

        val ids = distinctConfigurations.mapTo(linkedSetOf()) { it.id.toString() }
        _state.update { current ->
            current.copy(
                activeTests = current.activeTests + ids,
                sweep = LatencySweepUiState(configurationIds = ids)
            )
        }

        if (runCatching { LatencyTestService.start(appContext) }.isFailure) {
            clearActiveTests(ids)
            _state.update { current ->
                current.copy(sweep = current.sweep?.copy(running = false, cancelled = true))
            }
            _events.tryEmit(LatencyTestEvent.BackgroundStartFailed)
            return false
        }

        lateinit var runningJob: Job
        runningJob = scope.launch(start = CoroutineStart.LAZY) {
            var completedNormally = false
            try {
                LatencyTester.testAll(distinctConfigurations).collect { (id, result) ->
                    publishResult(id.toString(), result)
                }
                completedNormally = true
            } catch (_: ProbeNetworkUnavailable) {
                _events.emit(LatencyTestEvent.NetworkUnavailable)
            } catch (_: IOException) {
                _events.emit(LatencyTestEvent.BackgroundStartFailed)
            } finally {
                if (sweepJob === runningJob) {
                    sweepJob = null
                    clearActiveTests(ids)
                    persistResults()
                    _state.update { current ->
                        current.copy(
                            sweep = current.sweep?.copy(
                                running = false,
                                cancelled = !completedNormally
                            )
                        )
                    }
                    if (completedNormally) publishSweepResult(ids)
                }
            }
        }
        sweepJob = runningJob
        runningJob.start()
        return true
    }

    fun cancelAll() {
        val runningSweep = _state.value.sweep?.takeIf { it.running }
        val activeSweepJob = sweepJob
        sweepJob = null
        activeSweepJob?.cancel()
        singleJobs.values.toList().forEach(Job::cancel)
        singleJobs.clear()
        clearActiveTests()
        persistResults()
        _state.update { current ->
            current.copy(
                sweep = current.sweep?.copy(running = false, cancelled = runningSweep != null)
            )
        }
        if (runningSweep != null) {
            _events.tryEmit(
                LatencyTestEvent.Cancelled(runningSweep.completed, runningSweep.total)
            )
        }
    }

    fun retainConfigurations(configurationIds: Set<String>) {
        val removedActiveIds = _state.value.activeTests - configurationIds
        removedActiveIds.forEach { id -> singleJobs.remove(id)?.cancel() }
        _state.update { current ->
            val retainedActive = current.activeTests intersect configurationIds
            val retainedSweepIds = current.sweep?.configurationIds?.intersect(configurationIds)
            current.copy(
                results = current.results.filterKeys { it in configurationIds },
                activeTests = retainedActive,
                sweep = current.sweep?.copy(
                    configurationIds = retainedSweepIds.orEmpty(),
                    completed = retainedSweepIds.orEmpty().count { it !in retainedActive }
                )
            )
        }
        persistResults()
    }

    private fun clearActiveTests(configurationIds: Set<String>? = null) {
        _state.update { current ->
            val updated = if (configurationIds == null) {
                emptySet()
            } else {
                current.activeTests - configurationIds
            }
            if (updated == current.activeTests) current else current.copy(activeTests = updated)
        }
    }

    private fun publishResult(configurationId: String, result: LatencyResult) {
        _state.update { current ->
            if (configurationId !in current.activeTests) {
                val previous = current.results[configurationId] as? LatencyResult.Success
                val improving = previous != null && result is LatencyResult.Success && result.ms < previous.ms
                val owned = singleJobs[configurationId]?.isActive == true ||
                    (current.sweep?.running == true && configurationId in current.sweep.configurationIds)
                if (!improving || !owned) return@update current
            }
            val activeTests = current.activeTests - configurationId
            val sweep = current.sweep?.let { progress ->
                if (!progress.running || configurationId !in progress.configurationIds) {
                    progress
                } else {
                    progress.copy(
                        completed = progress.configurationIds.count { it !in activeTests }
                    )
                }
            }
            current.copy(
                results = current.results + (configurationId to result),
                activeTests = activeTests,
                sweep = sweep
            )
        }
    }

    private fun publishSweepResult(configurationIds: Set<String>) {
        val results = _state.value.results.filterKeys { it in configurationIds }
        val working = results.values.count { it is LatencyResult.Success }
        val unavailable = results.values.count {
            it == LatencyResult.Failed || it == LatencyResult.Insecure
        }
        _events.tryEmit(LatencyTestEvent.Completed(working, unavailable))
    }

    private fun persistResults() {
        preferences.edit()
            .putStringSet(KEY_LATENCY_RESULTS, encodePersistedLatencyResults(_state.value.results))
            .apply()
    }

    override fun close() {
        preferences.unregisterOnSharedPreferenceChangeListener(resultsListener)
        scope.cancel()
    }

    private companion object {
        const val UI_PREFERENCES = ProfileIdentityReferences.LATENCY_PREFERENCES
        // Do not mix old endpoint pings or full HTTP durations with scaled estimates.
        const val KEY_LATENCY_RESULTS = ProfileIdentityReferences.LATENCY_RESULTS
    }
}
