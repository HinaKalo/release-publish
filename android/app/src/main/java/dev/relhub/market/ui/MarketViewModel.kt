package dev.relhub.market.ui

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.relhub.market.core.AppOffer
import dev.relhub.market.core.Manifest
import dev.relhub.market.core.Release
import dev.relhub.market.core.RelhubException
import dev.relhub.market.core.SelfUpdate
import dev.relhub.market.data.AppDetail
import dev.relhub.market.data.MarketRepository
import dev.relhub.market.data.Settings
import dev.relhub.market.install.ApkInstaller
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** What the market is busy with right now; one job at a time keeps the UI honest. */
enum class Phase { DOWNLOADING, VERIFYING, INSTALLING }

data class JobState(
    val appId: String,
    val label: String,
    val phase: Phase,
    val done: Long = 0,
    val total: Long = 0,
) {
    val fraction: Float
        get() = if (total <= 0) 0f else (done.toFloat() / total).coerceIn(0f, 1f)
}

data class MarketUiState(
    val loading: Boolean = false,
    val error: String? = null,
    val message: String? = null,
    val serverName: String = "",
    val serverUrl: String = "",
    val channel: String = Settings.DEFAULT_CHANNEL,
    val offers: List<AppOffer> = emptyList(),
    val detail: AppDetail? = null,
    val detailLoading: Boolean = false,
    val job: JobState? = null,
    val installPrompt: ApkInstaller.Request? = null,
    val needsInstallPermission: Boolean = false,
    val selfUpdate: SelfUpdate = SelfUpdate.NONE,
    val selfAppId: String = "",
    val pinnedKeys: List<String> = emptyList(),
    val trustedOnFirstUse: Boolean = false,
    val cacheBytes: Long = 0,
)

/**
 * One screen's worth of state for the whole market. Every server call is verified
 * in the repository; this class only sequences work and turns failures into text.
 */
class MarketViewModel(app: Application) : AndroidViewModel(app) {

    private val repo = MarketRepository(app)
    private val settings = repo.settingsAccess

    private val _state = MutableStateFlow(MarketUiState(channel = settings.channel))
    val state: StateFlow<MarketUiState> = _state.asStateFlow()

    init {
        refresh()
    }

    fun refresh() {
        viewModelScope.launch {
            _state.update { it.copy(loading = true, error = null) }
            try {
                val info = withContext(Dispatchers.IO) {
                    repo.ensureTrustedKeys()
                    repo.serverInfo()
                }
                val offers = withContext(Dispatchers.IO) { repo.offers(channel = settings.channel) }
                settings.lastCheckAt = System.currentTimeMillis()
                _state.update {
                    it.copy(
                        loading = false,
                        serverName = info.name,
                        serverUrl = settings.serverUrl,
                        channel = settings.channel,
                        offers = offers,
                        selfAppId = settings.selfAppId,
                        pinnedKeys = settings.pinnedKeys,
                        trustedOnFirstUse = settings.trustedOnFirstUse,
                        cacheBytes = withContextSize(),
                    )
                }
                checkSelfUpdate(quiet = true)
            } catch (e: Exception) {
                _state.update { it.copy(loading = false, error = describe(e)) }
            }
        }
    }

    private suspend fun withContextSize(): Long = withContext(Dispatchers.IO) { repo.cacheBytes() }

    fun open(appId: String) {
        viewModelScope.launch {
            _state.update { it.copy(detailLoading = true, detail = null, error = null) }
            try {
                val detail = withContext(Dispatchers.IO) { repo.detail(appId, settings.channel) }
                _state.update { it.copy(detailLoading = false, detail = detail) }
            } catch (e: Exception) {
                _state.update { it.copy(detailLoading = false, error = describe(e)) }
            }
        }
    }

    fun closeDetail() = _state.update { it.copy(detail = null) }

    fun setChannel(channel: String) {
        settings.channel = channel
        _state.update { it.copy(channel = channel) }
        refresh()
        _state.value.detail?.let { open(it.app.id) }
    }

    fun saveServer(url: String) {
        settings.serverUrl = url
        // A different server means different keys: forget the pinned ones so the
        // first answer can be trusted again (the UI says so).
        settings.pinnedKeys = emptyList()
        _state.update { it.copy(serverUrl = settings.serverUrl, pinnedKeys = emptyList(), trustedOnFirstUse = false, detail = null) }
        refresh()
    }

    fun forgetPinnedKeys() {
        settings.pinnedKeys = emptyList()
        _state.update { it.copy(pinnedKeys = emptyList(), trustedOnFirstUse = false) }
        refresh()
    }

    fun clearCache() {
        viewModelScope.launch {
            withContext(Dispatchers.IO) { repo.clearCache() }
            _state.update { it.copy(cacheBytes = withContextSize(), message = "缓存已清理") }
        }
    }

    fun consumeMessage() = _state.update { it.copy(message = null, error = null) }

    /** Installs what the selected channel offers. */
    fun install(appId: String) {
        viewModelScope.launch {
            val label = nameOf(appId)
            _state.update { it.copy(job = JobState(appId, label, Phase.DOWNLOADING), error = null) }
            try {
                val manifest = withContext(Dispatchers.IO) { repo.manifestFor(appId, settings.channel) }
                val apk = download(appId, label, manifest)
                startInstaller(appId, apk, manifest, selfInstall = false)
            } catch (e: Exception) {
                _state.update { it.copy(job = null, error = describe(e)) }
            }
        }
    }

    /** Installs one specific history entry the user picked. */
    fun installRelease(appId: String, release: Release) {
        viewModelScope.launch {
            val label = nameOf(appId)
            _state.update { it.copy(job = JobState(appId, label, Phase.DOWNLOADING), error = null) }
            try {
                val apk = withContext(Dispatchers.IO) {
                    repo.stageHistory(appId, release, settings.channel) { done, total ->
                        _state.update { s -> s.copy(job = s.job?.copy(done = done, total = total)) }
                    }
                }
                val manifest = Manifest.forRelease(release, settings.channel)
                startInstaller(appId, apk, manifest, selfInstall = false)
            } catch (e: Exception) {
                _state.update { it.copy(job = null, error = describe(e)) }
            }
        }
    }

    /** The market's own update: same pipeline, but the package must be ours. */
    fun installSelf() {
        val manifest = _state.value.selfUpdate.manifest ?: return
        viewModelScope.launch {
            _state.update { it.copy(job = JobState(settings.selfAppId, "应用市场", Phase.DOWNLOADING), error = null) }
            try {
                val apk = withContext(Dispatchers.IO) {
                    repo.stageSelf(manifest) { done, total ->
                        _state.update { s -> s.copy(job = s.job?.copy(done = done, total = total)) }
                    }
                }
                startInstaller(settings.selfAppId, apk, manifest, selfInstall = true)
            } catch (e: Exception) {
                _state.update { it.copy(job = null, error = describe(e)) }
            }
        }
    }

    fun checkSelfUpdate(quiet: Boolean = false) {
        viewModelScope.launch {
            try {
                val update = withContext(Dispatchers.IO) { repo.selfUpdate(settings.channel) }
                _state.update { it.copy(selfUpdate = update) }
            } catch (e: Exception) {
                if (!quiet) _state.update { it.copy(error = describe(e)) }
            }
        }
    }

    private suspend fun download(appId: String, label: String, manifest: Manifest): File =
        withContext(Dispatchers.IO) {
            val apk = repo.stage(appId, manifest) { done, total ->
                _state.update { s -> s.copy(job = s.job?.copy(done = done, total = total)) }
            }
            _state.update { s -> s.copy(job = s.job?.copy(phase = Phase.VERIFYING)) }
            apk
        }

    private fun startInstaller(appId: String, apk: File, manifest: Manifest, selfInstall: Boolean) {
        if (!repo.canInstall()) {
            _state.update {
                it.copy(job = null, needsInstallPermission = true, message = "需要允许「安装未知应用」才能安装")
            }
            return
        }
        val request = repo.installRequest(apk, manifest, selfInstall)
        _state.update { it.copy(job = it.job?.copy(phase = Phase.INSTALLING), installPrompt = request) }
    }

    fun installerSettingsIntent() = repo.installerSettingsIntent()

    fun dismissPermissionDialog() = _state.update { it.copy(needsInstallPermission = false) }

    /** Called by the activity when the system install dialog comes back. */
    fun onInstallResult(status: Int, message: String?) {
        val prompt = _state.value.installPrompt
        if (prompt != null && status != ApkInstaller.STATUS_SUCCESS) repo.abandonInstall(prompt.sessionId)
        _state.update {
            it.copy(
                installPrompt = null,
                job = null,
                message = if (status == ApkInstaller.STATUS_SUCCESS) "安装完成" else "未安装：${message ?: "已取消"}",
            )
        }
        refresh()
        _state.value.detail?.let { open(it.app.id) }
    }

    fun consumeInstallPrompt() = _state.update { it.copy(installPrompt = null) }

    private fun nameOf(appId: String): String =
        _state.value.offers.firstOrNull { it.app.id == appId }?.name ?: appId

    private fun describe(e: Throwable): String = when (e) {
        is RelhubException -> when (e.code) {
            "invalid_argument" -> "校验失败：${e.message}"
            "not_found" -> "服务器上没有这个应用或版本"
            "network" -> "连不上服务器：${e.message}"
            "unauthorized", "forbidden" -> "没有权限：${e.message}"
            "checksum_mismatch" -> "安装包与清单不一致，已丢弃"
            else -> "${e.code}：${e.message}"
        }
        else -> e.message ?: e::class.java.simpleName
    }
}
