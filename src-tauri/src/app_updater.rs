use serde::Serialize;
use tauri::{AppHandle, WebviewWindow};

#[cfg(feature = "official-distribution")]
use tauri::{ipc::Channel, State};

#[cfg(feature = "official-distribution")]
pub(crate) const UPDATE_TARGET: &str = "macos-universal-official-stable";

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpdateCheck {
    supported: bool,
    available: bool,
    current_version: String,
    version: Option<String>,
    notes: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpdateStatus {
    supported: bool,
    automatic_checks: bool,
    automatic_install: bool,
    installing: bool,
    error: Option<String>,
    checking: bool,
    checked_at: Option<u64>,
    result: Option<UpdateCheck>,
    revision: u64,
}

#[tauri::command]
pub(crate) fn get_update_status(
    app: AppHandle,
    window: WebviewWindow,
) -> Result<UpdateStatus, String> {
    if !matches!(window.label(), "settings" | "main") {
        return Err("Update status is only available in Macnu windows.".to_string());
    }
    #[cfg(feature = "official-distribution")]
    {
        use tauri::Manager;
        app.state::<official::UpdateOperationState>().snapshot()
    }
    #[cfg(feature = "source-build")]
    {
        let _ = app;
        Ok(UpdateStatus {
            supported: false,
            automatic_checks: false,
            automatic_install: false,
            installing: false,
            error: None,
            checking: false,
            checked_at: None,
            result: None,
            revision: 0,
        })
    }
}

#[cfg(feature = "official-distribution")]
pub(crate) use official::{configure_automatic_checks, start_background_checks};

#[derive(Debug, Clone, Serialize)]
#[cfg(feature = "official-distribution")]
#[serde(tag = "event", rename_all = "camelCase")]
pub(crate) enum UpdateInstallEvent {
    Started {
        #[serde(rename = "contentLength")]
        content_length: Option<u64>,
    },
    Progress {
        #[serde(rename = "chunkLength")]
        chunk_length: usize,
        downloaded: usize,
    },
    Verifying,
    Installing,
    Restarting,
}

fn require_settings_window(window: &WebviewWindow) -> Result<(), String> {
    if window.label() == "settings" {
        Ok(())
    } else {
        Err("Updates can only be managed from Macnu Settings.".to_string())
    }
}

#[cfg(feature = "official-distribution")]
mod official {
    use super::{require_settings_window, UpdateCheck, UpdateInstallEvent, UPDATE_TARGET};
    use crate::update_policy::{
        is_stable_upgrade, verify_update_archive, verify_update_signature, UPDATE_ARCHIVE_LIMIT,
    };
    use semver::Version;
    use std::{
        ffi::OsStr,
        io::Read,
        path::Path,
        sync::{
            atomic::{AtomicBool, Ordering},
            Mutex,
        },
        time::Duration,
    };
    use tauri::{ipc::Channel, AppHandle, Emitter, Manager, State, WebviewWindow};
    use tauri_plugin_updater::{Update, UpdaterExt};

    const RELEASE_HOST: &str = "github.com";
    const RELEASE_PATH_PREFIX: &str = "/sohaibilyas/macnu/releases/download/";
    const UPDATE_CHECK_TIMEOUT: Duration = Duration::from_secs(12);
    const UPDATE_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
    const UPDATE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(180);
    const UPDATE_DOWNLOAD_CHUNK_SIZE: usize = 64 * 1024;
    const UPDATE_INITIAL_CAPACITY_LIMIT: usize = 8 * 1024 * 1024;
    const UPDATE_REDIRECT_LIMIT: usize = 5;
    pub(crate) struct UpdateOperationState {
        busy: AtomicBool,
        runtime: Mutex<UpdateRuntime>,
    }

    struct UpdateRuntime {
        schedule: crate::update_schedule::UpdateSchedule,
        automatic_install: bool,
        installing: bool,
        error: Option<String>,
        retry_install_at: u64,
        result: Option<UpdateCheck>,
        checked_at: Option<u64>,
        checking: bool,
        revision: u64,
    }

    impl Default for UpdateOperationState {
        fn default() -> Self {
            Self {
                busy: AtomicBool::new(false),
                runtime: Mutex::new(UpdateRuntime {
                    schedule: crate::update_schedule::UpdateSchedule::new(now(), false),
                    automatic_install: false,
                    installing: false,
                    error: None,
                    retry_install_at: 0,
                    result: None,
                    checked_at: None,
                    checking: false,
                    revision: 0,
                }),
            }
        }
    }

    fn now() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs()
    }

    impl UpdateOperationState {
        pub(crate) fn snapshot(&self) -> Result<super::UpdateStatus, String> {
            let runtime = self
                .runtime
                .lock()
                .map_err(|_| "The update status is unavailable.")?;
            Ok(super::UpdateStatus {
                supported: true,
                automatic_checks: runtime.schedule.enabled,
                automatic_install: runtime.automatic_install,
                installing: runtime.installing,
                error: runtime.error.clone(),
                checking: runtime.checking,
                checked_at: runtime.checked_at,
                result: runtime.result.clone(),
                revision: runtime.revision,
            })
        }

        fn finish_check(&self, result: &Result<UpdateCheck, String>, generation: Option<u64>) {
            if let Ok(mut runtime) = self.runtime.lock() {
                runtime.checking = false;
                runtime.revision += 1;
                // Turning automatic checks off invalidates a background response
                // already in flight, including an off/on toggle during the request.
                if generation.is_some_and(|value| value != runtime.schedule.generation) {
                    return;
                }
                runtime.schedule.finished(now(), result.is_ok());
                runtime.error = result.as_ref().err().cloned();
                if let Ok(check) = result {
                    runtime.result = Some(check.clone());
                    runtime.checked_at = Some(now());
                }
                // A network failure keeps the last verified availability result.
            }
        }
    }

    fn emit_status(app: &AppHandle) {
        if let Ok(status) = app.state::<UpdateOperationState>().snapshot() {
            let _ = app.emit("update-status-changed", status);
        }
    }

    pub(crate) fn configure_automatic_checks(
        app: &AppHandle,
        enabled: bool,
        install: bool,
    ) -> Result<(), String> {
        {
            let operations = app.state::<UpdateOperationState>();
            let mut runtime = operations
                .runtime
                .lock()
                .map_err(|_| "The update status is unavailable.")?;
            runtime.schedule.set_enabled(enabled, now());
            if runtime.automatic_install != (enabled && install) {
                runtime.automatic_install = enabled && install;
                runtime.schedule.generation = runtime.schedule.generation.wrapping_add(1);
                runtime.retry_install_at = 0;
            }
            runtime.revision += 1;
        }
        emit_status(app);
        Ok(())
    }

    pub(crate) fn start_background_checks(app: AppHandle) -> Result<(), std::io::Error> {
        let (enabled, install) = app
            .state::<crate::PreferencesState>()
            .preferences
            .lock()
            .map(|p| (p.automatic_update_checks, p.automatic_update_install))
            .unwrap_or_default();
        configure_automatic_checks(&app, enabled, install).map_err(std::io::Error::other)?;
        std::thread::Builder::new()
            .name("macnu-update-checks".to_string())
            .spawn(move || {
                loop {
                    // Wall-clock deadlines catch overdue checks after sleep within
                    // this polling interval. No work is added to menu interaction.
                    std::thread::sleep(Duration::from_secs(30));
                    tauri::async_runtime::block_on(async {
                        background_check(&app).await;
                        background_install(&app).await;
                    });
                }
            })?;
        Ok(())
    }

    async fn background_check(app: &AppHandle) {
        let operations = app.state::<UpdateOperationState>();
        // Checks and installation share one guard; a busy updater is retried
        // at the next tick, never queued behind or run alongside installation.
        let Ok(operation) = operations.acquire() else {
            return;
        };
        let generation = {
            let Ok(mut runtime) = operations.runtime.lock() else {
                return;
            };
            if !runtime.schedule.due(now()) {
                return;
            }
            runtime.checking = true;
            runtime.revision += 1;
            runtime.schedule.generation
        };
        emit_status(app);
        let result = query_update(app).await;
        operations.finish_check(&result, Some(generation));
        drop(operation);
        emit_status(app);
    }

    impl UpdateRuntime {
        fn pending_install(&self, timestamp: u64) -> Option<(u64, String)> {
            if !self.schedule.enabled
                || !self.automatic_install
                || self.checking
                || self.installing
                || timestamp < self.retry_install_at
            {
                return None;
            }
            let result = self.result.as_ref()?;
            if !result.available {
                return None;
            }
            Some((self.schedule.generation, result.version.clone()?))
        }
    }

    fn idle_for_install(app: &AppHandle) -> bool {
        #[cfg(target_os = "macos")]
        {
            (unsafe { crate::macnu_idle_for_update() })
                && ["settings", "main"].iter().all(|label| {
                    app.get_webview_window(label)
                        .is_some_and(|window| matches!(window.is_visible(), Ok(false)))
                })
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = app;
            false
        }
    }

    async fn background_install(app: &AppHandle) {
        let operations = app.state::<UpdateOperationState>();
        let Some((generation, version)) = operations
            .runtime
            .lock()
            .ok()
            .and_then(|runtime| runtime.pending_install(now()))
        else {
            return;
        };
        if !idle_for_install(app) {
            return;
        }
        let Ok(_guard) = operations.acquire() else {
            return;
        };
        {
            let Ok(mut runtime) = operations.runtime.lock() else {
                return;
            };
            if runtime.pending_install(now()) != Some((generation, version.clone())) {
                return;
            }
            runtime.installing = true;
            runtime.revision += 1;
        }
        emit_status(app);
        let result = install_verified_update(app, version, None, Some(generation)).await;
        if let Ok(mut runtime) = operations.runtime.lock() {
            runtime.installing = false;
            runtime.revision += 1;
            if runtime.schedule.generation == generation {
                runtime.retry_install_at = now() + if result.is_err() { 900 } else { 120 };
                runtime.error = result.err();
            }
        }
        emit_status(app);
    }

    struct UpdateOperationGuard<'a> {
        busy: &'a AtomicBool,
    }

    impl UpdateOperationState {
        fn acquire(&self) -> Result<UpdateOperationGuard<'_>, String> {
            self.busy
                .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                .map_err(|_| "An update operation is already running.".to_string())?;
            Ok(UpdateOperationGuard { busy: &self.busy })
        }
    }

    impl Drop for UpdateOperationGuard<'_> {
        fn drop(&mut self) {
            self.busy.store(false, Ordering::SeqCst);
        }
    }

    fn clean_notes(notes: Option<String>) -> Option<String> {
        let clean = notes?
            .chars()
            .filter(|character| !character.is_control() || matches!(character, '\n' | '\r' | '\t'))
            .take(6_000)
            .collect::<String>()
            .trim()
            .to_string();
        (!clean.is_empty()).then_some(clean)
    }

    fn validate_release_url(update: &Update) -> Result<(), String> {
        let expected_path = format!("{RELEASE_PATH_PREFIX}v{}/Macnu.app.tar.gz", update.version);
        let url = &update.download_url;
        let valid = url.scheme() == "https"
            && url.host_str() == Some(RELEASE_HOST)
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
            && url.path() == expected_path
            && url.query().is_none()
            && url.fragment().is_none();
        if valid {
            Ok(())
        } else {
            Err("The update points to an unexpected download location.".to_string())
        }
    }

    fn validate_update_metadata(
        update: &Update,
        current_version: &Version,
    ) -> Result<Version, String> {
        if update.target != UPDATE_TARGET {
            return Err("The update is for a different Macnu release channel.".to_string());
        }
        let announced = Version::parse(&update.version)
            .map_err(|_| "The update has an invalid version.".to_string())?;
        if !is_stable_upgrade(current_version, &announced) {
            return Err("Macnu refused a non-stable or non-newer update.".to_string());
        }
        validate_release_url(update)?;
        Ok(announced)
    }

    fn installation_bundle_from_executable(executable: &Path) -> Option<&Path> {
        if executable.file_name() != Some(OsStr::new("macnu")) {
            return None;
        }
        let macos = executable.parent()?;
        if macos.file_name() != Some(OsStr::new("MacOS")) {
            return None;
        }
        let contents = macos.parent()?;
        if contents.file_name() != Some(OsStr::new("Contents")) {
            return None;
        }
        let app_bundle = contents.parent()?;
        if app_bundle.file_name() != Some(OsStr::new("Macnu.app")) {
            return None;
        }
        Some(app_bundle)
    }

    fn ensure_install_location() -> Result<(), String> {
        let executable = std::env::current_exe()
            .map_err(|_| "Macnu could not determine its installation location.".to_string())?;
        let app_bundle = installation_bundle_from_executable(&executable).ok_or_else(|| {
            "Run Macnu from an intact Macnu.app bundle before installing updates.".to_string()
        })?;
        let translocated = app_bundle
            .components()
            .any(|component| component.as_os_str() == "AppTranslocation");
        if app_bundle.starts_with("/Volumes") || translocated {
            Err("Move Macnu to Applications and reopen it before installing updates.".to_string())
        } else {
            Ok(())
        }
    }

    fn allowed_release_transport(url: &reqwest::Url) -> bool {
        let github_host = url
            .host_str()
            .is_some_and(|host| host == RELEASE_HOST || host.ends_with(".githubusercontent.com"));
        url.scheme() == "https"
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
            && github_host
    }

    fn release_redirect_policy() -> reqwest::redirect::Policy {
        reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() > UPDATE_REDIRECT_LIMIT
                || !allowed_release_transport(attempt.url())
            {
                attempt.stop()
            } else {
                attempt.follow()
            }
        })
    }

    fn read_bounded<R, S, P>(
        reader: &mut R,
        content_length: Option<u64>,
        limit: usize,
        on_start: S,
        mut on_chunk: P,
    ) -> Result<Vec<u8>, String>
    where
        R: Read,
        S: FnOnce(Option<u64>),
        P: FnMut(usize, usize),
    {
        if content_length.is_some_and(|length| length > limit as u64) {
            return Err("The downloaded update is larger than Macnu allows.".to_string());
        }
        on_start(content_length);

        let initial_capacity = content_length
            .and_then(|length| usize::try_from(length).ok())
            .unwrap_or_default()
            .min(UPDATE_INITIAL_CAPACITY_LIMIT)
            .min(limit);
        let mut bytes = Vec::with_capacity(initial_capacity);
        let mut chunk = [0u8; UPDATE_DOWNLOAD_CHUNK_SIZE];
        loop {
            let chunk_length = reader
                .read(&mut chunk)
                .map_err(|_| "The update download was interrupted.".to_string())?;
            if chunk_length == 0 {
                break;
            }

            let downloaded = bytes
                .len()
                .checked_add(chunk_length)
                .ok_or_else(|| "The downloaded update is too large.".to_string())?;
            if downloaded > limit {
                return Err("The downloaded update is larger than Macnu allows.".to_string());
            }
            bytes.extend_from_slice(&chunk[..chunk_length]);
            on_chunk(chunk_length, downloaded);
        }
        Ok(bytes)
    }

    fn download_bounded_update(
        update: &Update,
        on_event: &impl Fn(UpdateInstallEvent),
    ) -> Result<Vec<u8>, String> {
        let mut headers = update.headers.clone();
        if !headers.contains_key(reqwest::header::ACCEPT) {
            headers.insert(
                reqwest::header::ACCEPT,
                reqwest::header::HeaderValue::from_static("application/octet-stream"),
            );
        }

        let mut client = reqwest::blocking::Client::builder()
            .user_agent(concat!("Macnu/", env!("CARGO_PKG_VERSION"), " updater"))
            .connect_timeout(UPDATE_CONNECT_TIMEOUT)
            .timeout(UPDATE_DOWNLOAD_TIMEOUT)
            .redirect(release_redirect_policy());
        if update.no_proxy {
            client = client.no_proxy();
        } else if let Some(proxy) = &update.proxy {
            let proxy = reqwest::Proxy::all(proxy.as_str())
                .map_err(|_| "Macnu could not configure the update proxy.".to_string())?;
            client = client.proxy(proxy);
        }

        let mut response = client
            .build()
            .map_err(|_| "Macnu could not prepare the update download.".to_string())?
            .get(update.download_url.clone())
            .headers(headers)
            .send()
            .map_err(|_| "Macnu could not download the update. Try again shortly.".to_string())?;

        if !response.status().is_success() || !allowed_release_transport(response.url()) {
            return Err("The update server refused the secure download.".to_string());
        }

        let content_length = response.content_length();
        let bytes = read_bounded(
            &mut response,
            content_length,
            UPDATE_ARCHIVE_LIMIT,
            |content_length| {
                on_event(UpdateInstallEvent::Started { content_length });
            },
            |chunk_length, downloaded| {
                on_event(UpdateInstallEvent::Progress {
                    chunk_length,
                    downloaded,
                });
            },
        )?;

        on_event(UpdateInstallEvent::Verifying);
        verify_update_signature(&bytes, &update.signature)?;
        Ok(bytes)
    }
    async fn checked_update(app: &AppHandle) -> Result<Option<(Update, Version)>, String> {
        let current_version = app.package_info().version.clone();
        let update = app
            .updater_builder()
            .timeout(UPDATE_CHECK_TIMEOUT)
            .build()
            .map_err(|_| "Macnu's official updater is not configured.".to_string())?
            .check()
            .await
            .map_err(|_| "Macnu could not check for updates. Try again shortly.".to_string())?;

        match update {
            Some(update) => {
                let announced = validate_update_metadata(&update, &current_version)?;
                Ok(Some((update, announced)))
            }
            None => Ok(None),
        }
    }

    async fn query_update(app: &AppHandle) -> Result<UpdateCheck, String> {
        let current_version = app.package_info().version.to_string();
        let update = checked_update(app).await?;
        Ok(match update {
            Some((update, announced)) => UpdateCheck {
                supported: true,
                available: true,
                current_version,
                version: Some(announced.to_string()),
                notes: clean_notes(update.body),
            },
            None => UpdateCheck {
                supported: true,
                available: false,
                current_version,
                version: None,
                notes: None,
            },
        })
    }

    pub(crate) async fn check_for_updates_impl(
        app: AppHandle,
        window: WebviewWindow,
        operations: State<'_, UpdateOperationState>,
    ) -> Result<UpdateCheck, String> {
        require_settings_window(&window)?;
        let operation = operations.acquire()?;
        {
            let mut runtime = operations
                .runtime
                .lock()
                .map_err(|_| "The update status is unavailable.")?;
            runtime.checking = true;
            runtime.revision += 1;
        }
        emit_status(&app);
        let result = query_update(&app).await;
        operations.finish_check(&result, None);
        drop(operation);
        emit_status(&app);
        result
    }

    pub(crate) async fn install_update_impl(
        app: AppHandle,
        window: WebviewWindow,
        expected_version: String,
        on_event: Channel<UpdateInstallEvent>,
        operations: State<'_, UpdateOperationState>,
    ) -> Result<(), String> {
        require_settings_window(&window)?;
        let _operation = operations.acquire()?;
        install_verified_update(&app, expected_version, Some(on_event), None).await
    }

    async fn install_verified_update(
        app: &AppHandle,
        expected_version: String,
        channel: Option<Channel<UpdateInstallEvent>>,
        automatic_generation: Option<u64>,
    ) -> Result<(), String> {
        ensure_install_location()?;
        let on_event = move |event| {
            if let Some(channel) = &channel {
                let _ = channel.send(event);
            }
        };
        let expected = Version::parse(&expected_version)
            .map_err(|_| "The selected update version is invalid.".to_string())?;
        let current = app.package_info().version.clone();
        let Some((update, announced)) = checked_update(&app).await? else {
            return Err("That update is no longer available.".to_string());
        };
        if announced != expected {
            return Err("A newer release is available. Check again before installing.".to_string());
        }

        let download_update = update.clone();
        let download_channel = on_event.clone();
        let bytes = tauri::async_runtime::spawn_blocking(move || {
            download_bounded_update(&download_update, &download_channel)
        })
        .await
        .map_err(|_| "The update download stopped unexpectedly.".to_string())??;

        verify_update_archive(&bytes, &announced, Some(&current))?;
        if let Some(generation) = automatic_generation {
            // The user may have resumed work or opted out during the download.
            if !idle_for_install(app) {
                return Ok(());
            }
            let operations = app.state::<UpdateOperationState>();
            let runtime = operations
                .runtime
                .lock()
                .map_err(|_| "Update settings unavailable.")?;
            if !runtime.automatic_install || runtime.schedule.generation != generation {
                return Ok(());
            }
        }
        on_event(UpdateInstallEvent::Installing);
        update.install(&bytes).map_err(|_| {
            "macOS could not install the update. The existing app was kept.".to_string()
        })?;

        on_event(UpdateInstallEvent::Restarting);
        app.restart()
    }

    #[cfg(test)]
    mod tests {
        use super::{allowed_release_transport, installation_bundle_from_executable, read_bounded};
        use reqwest::Url;
        use std::{io::Cursor, path::Path};

        fn available_check() -> super::UpdateCheck {
            super::UpdateCheck {
                supported: true,
                available: true,
                current_version: "0.5.2".into(),
                version: Some("0.5.3".into()),
                notes: None,
            }
        }

        #[test]
        fn automatic_install_requires_consent_a_known_update_and_no_backoff() {
            let operations = super::UpdateOperationState::default();
            operations.finish_check(&Ok(available_check()), None);
            let mut runtime = operations.runtime.lock().unwrap();
            runtime.schedule.set_enabled(true, 1);
            assert!(runtime.pending_install(2).is_none());
            runtime.automatic_install = true;
            assert!(runtime.pending_install(2).is_some());
            runtime.retry_install_at = 10;
            assert!(runtime.pending_install(9).is_none());
            runtime.schedule.set_enabled(false, 10);
            assert!(runtime.pending_install(11).is_none());
        }

        #[test]
        fn checking_and_installation_cannot_overlap() {
            let operations = super::UpdateOperationState::default();
            let guard = operations.acquire().unwrap();
            assert!(operations.acquire().is_err());
            drop(guard);
            assert!(operations.acquire().is_ok());
        }

        #[test]
        fn failed_background_checks_keep_known_updates_and_last_success_time() {
            let operations = super::UpdateOperationState::default();
            operations.finish_check(&Ok(available_check()), None);
            let before = operations.snapshot().unwrap();
            operations.finish_check(&Err("offline".into()), None);
            let after = operations.snapshot().unwrap();
            assert_eq!(before.checked_at, after.checked_at);
            assert_eq!(after.result.unwrap().version.as_deref(), Some("0.5.3"));
            assert!(!after.checking);
            assert!(after.revision > before.revision);
        }

        #[test]
        fn toggling_off_discards_inflight_automatic_result() {
            let operations = super::UpdateOperationState::default();
            let generation = {
                let mut runtime = operations.runtime.lock().unwrap();
                runtime.schedule.set_enabled(true, super::now());
                let generation = runtime.schedule.generation;
                runtime.schedule.set_enabled(false, super::now());
                generation
            };
            operations.finish_check(&Ok(available_check()), Some(generation));
            let status = operations.snapshot().unwrap();
            assert!(!status.automatic_checks);
            assert!(status.result.is_none());
            assert!(status.checked_at.is_none());
            assert!(!status.checking);
            // Manual checks are still usable when automatic checks are off.
            operations.finish_check(&Ok(available_check()), None);
            assert!(operations.snapshot().unwrap().result.unwrap().available);
        }

        #[test]
        fn current_result_clears_old_update_indicator() {
            let operations = super::UpdateOperationState::default();
            operations.finish_check(&Ok(available_check()), None);
            let mut current = available_check();
            current.available = false;
            current.version = None;
            operations.finish_check(&Ok(current), None);
            assert!(!operations.snapshot().unwrap().result.unwrap().available);
        }

        #[test]
        fn updater_redirects_stay_on_secure_github_transport() {
            for allowed in [
                "https://github.com/sohaibilyas/macnu/releases/download/v0.2.0/Macnu.app.tar.gz",
                "https://release-assets.githubusercontent.com/github-production-release-asset/file",
                "https://objects.githubusercontent.com/github-production-release-asset/file",
            ] {
                assert!(allowed_release_transport(&Url::parse(allowed).unwrap()));
            }

            for denied in [
                "http://github.com/sohaibilyas/macnu/releases/download/v0.2.0/Macnu.app.tar.gz",
                "https://github.com:444/sohaibilyas/macnu/releases/download/v0.2.0/Macnu.app.tar.gz",
                "https://example.com/Macnu.app.tar.gz",
                "https://githubusercontent.com.evil.example/Macnu.app.tar.gz",
            ] {
                assert!(!allowed_release_transport(&Url::parse(denied).unwrap()));
            }
        }

        #[test]
        fn installer_accepts_only_the_exact_macnu_app_bundle_shape() {
            let executable = Path::new("/Applications/Macnu.app/Contents/MacOS/macnu");
            assert_eq!(
                installation_bundle_from_executable(executable),
                Some(Path::new("/Applications/Macnu.app"))
            );

            for unsafe_path in [
                "/Users/me/Downloads/macnu",
                "/Users/me/Downloads/Macnu.app/macnu",
                "/Applications/Other.app/Contents/MacOS/macnu",
                "/Applications/Macnu.app/Contents/Helpers/macnu",
                "/Applications/Macnu.app/Contents/MacOS/other",
            ] {
                assert_eq!(
                    installation_bundle_from_executable(Path::new(unsafe_path)),
                    None,
                    "unexpectedly accepted {unsafe_path}"
                );
            }
        }

        #[test]
        fn bounded_reader_accepts_an_exact_limit_payload() {
            let mut reader = Cursor::new(b"12345".as_slice());
            let mut started = None;
            let mut progress = Vec::new();
            let bytes = read_bounded(
                &mut reader,
                Some(5),
                5,
                |length| started = Some(length),
                |chunk, downloaded| progress.push((chunk, downloaded)),
            )
            .unwrap();

            assert_eq!(bytes, b"12345");
            assert_eq!(started, Some(Some(5)));
            assert_eq!(progress, vec![(5, 5)]);
        }

        #[test]
        fn bounded_reader_rejects_an_oversized_declared_length_before_starting() {
            let mut reader = Cursor::new(b"12345".as_slice());
            let mut started = false;
            let result = read_bounded(&mut reader, Some(6), 5, |_| started = true, |_, _| {});

            assert!(result.is_err());
            assert!(!started);
            assert_eq!(reader.position(), 0);
        }

        #[test]
        fn bounded_reader_rejects_a_chunked_payload_past_the_limit() {
            let mut reader = Cursor::new(b"123456".as_slice());
            let mut started = false;
            let result = read_bounded(&mut reader, None, 5, |_| started = true, |_, _| {});

            assert!(result.is_err());
            assert!(started);
        }
    }
}

#[cfg(feature = "official-distribution")]
pub(crate) use crate::update_policy::is_stable_upgrade;
#[cfg(feature = "official-distribution")]
pub(crate) use official::UpdateOperationState;

#[cfg(feature = "official-distribution")]
#[tauri::command]
pub(crate) async fn check_for_updates(
    app: AppHandle,
    window: WebviewWindow,
    operations: State<'_, UpdateOperationState>,
) -> Result<UpdateCheck, String> {
    official::check_for_updates_impl(app, window, operations).await
}

#[cfg(feature = "official-distribution")]
#[tauri::command]
pub(crate) async fn install_update(
    app: AppHandle,
    window: WebviewWindow,
    expected_version: String,
    on_event: Channel<UpdateInstallEvent>,
    operations: State<'_, UpdateOperationState>,
) -> Result<(), String> {
    official::install_update_impl(app, window, expected_version, on_event, operations).await
}

#[cfg(feature = "source-build")]
#[tauri::command]
pub(crate) async fn check_for_updates(
    app: AppHandle,
    window: WebviewWindow,
) -> Result<UpdateCheck, String> {
    require_settings_window(&window)?;
    Ok(UpdateCheck {
        supported: false,
        available: false,
        current_version: app.package_info().version.to_string(),
        version: None,
        notes: None,
    })
}

#[cfg(feature = "source-build")]
#[tauri::command]
pub(crate) async fn install_update(
    _app: AppHandle,
    window: WebviewWindow,
    _expected_version: String,
) -> Result<(), String> {
    require_settings_window(&window)?;
    Err("Official updates are not included in source builds.".to_string())
}
