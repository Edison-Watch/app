//! One record per installer (desktop app, install script, Windows setup), so
//! an uninstaller removes only what it installed and leaves the service to
//! another SealGate install when one remains.
//!
//! `install --installer <id> --profile <name>` writes
//! `~/.config/sealgate-stdiod/installs/<id>.json` with the exe that ran it.
//! `uninstall --installer <id>` reads it back:
//!
//! - The installer's profile is deleted (`--purge`) or turned off, unless
//!   another installer still uses the same profile.
//! - If another installer remains, the service keeps running. When it ran
//!   the exe that is going away, it moves to the other installer's exe.
//! - Otherwise the service stops.
//!
//! Installs from before records (0.6.26 and older) wrote none. When a newer
//! exe moves their root sign-in into a profile, [`adopt_legacy`] records them
//! and brings their exe up to date, since an old exe cannot read profiles.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use tracing::{info, warn};

use crate::{paths, platform};

pub const INSTALLS_DIRECTORY: &str = "installs";

/// A profile that an uninstaller kept but that must not connect: the
/// daemon skips a profile folder with this file. Signing in again or
/// `install --installer` for the profile removes it.
pub const DISABLED_MARKER: &str = "disabled";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InstallRecord {
    pub id: String,
    pub profile: Option<String>,
    pub bin: PathBuf,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub installed_at: Option<String>,
}

fn installs_dir() -> Result<PathBuf> {
    Ok(paths::root_config_dir()?.join(INSTALLS_DIRECTORY))
}

fn record_path(dir: &Path, id: &str) -> PathBuf {
    dir.join(format!("{id}.json"))
}

fn read_all_in(dir: &Path) -> Result<Vec<InstallRecord>> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
    };
    let mut records = Vec::new();
    for entry in entries {
        let path = entry?.path();
        if path.extension().is_some_and(|ext| ext == "json") {
            match std::fs::read_to_string(&path)
                .map_err(anyhow::Error::from)
                .and_then(|body| Ok(serde_json::from_str::<InstallRecord>(&body)?))
            {
                Ok(record) => records.push(record),
                Err(error) => {
                    warn!(%error, path = %path.display(), "skipping an unreadable install record")
                }
            }
        }
    }
    records.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(records)
}

fn write(dir: &Path, record: &InstallRecord) -> Result<()> {
    std::fs::create_dir_all(dir)?;
    let path = record_path(dir, &record.id);
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_vec_pretty(record)?)?;
    std::fs::rename(&tmp, &path).with_context(|| format!("writing {}", path.display()))
}

pub fn is_disabled(profile_dir: &Path) -> bool {
    profile_dir.join(DISABLED_MARKER).exists()
}

/// Let a profile connect again.
pub fn enable(profile: &str) -> Result<()> {
    let marker = paths::profile_dir(profile)?.join(DISABLED_MARKER);
    match std::fs::remove_file(&marker) {
        Ok(()) => {
            info!(profile, "profile turned on again");
            Ok(())
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error).with_context(|| format!("removing {}", marker.display())),
    }
}

fn disable(profile: &str) -> Result<()> {
    let dir = paths::profile_dir(profile)?;
    if dir.join("config.toml").exists() {
        std::fs::write(dir.join(DISABLED_MARKER), b"")?;
        info!(profile, "profile kept, turned off");
    }
    Ok(())
}

/// Record that installer `id` installed this exe for `profile`, and turn the
/// profile on (a reinstall that skips the sign-in still connects again).
pub fn record_install(id: &str, profile: Option<&str>) -> Result<()> {
    let bin = crate::update::current_exe().ok_or_else(|| anyhow!("could not resolve this exe"))?;
    if let Some(profile) = profile {
        enable(profile)?;
    }
    write(
        &installs_dir()?,
        &InstallRecord {
            id: id.to_owned(),
            profile: profile.map(str::to_owned),
            bin,
            version: Some(crate::DAEMON_VERSION.to_owned()),
            installed_at: Some(chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string()),
        },
    )
}

/// What [`plan_uninstall`] decided.
#[derive(Debug, PartialEq, Eq)]
pub struct UninstallPlan {
    /// The installer's profile, and what happens to it.
    pub profile: Option<(String, ProfileAction)>,
    /// Installers that stay, with an exe that is still there.
    pub remaining: Vec<InstallRecord>,
    /// Records that go: this installer's, others whose exe is gone, and
    /// (when the uninstaller deletes the exe) others that ran the same exe.
    pub remove_records: Vec<String>,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum ProfileAction {
    Delete,
    TurnOff,
    /// Another installer still uses it.
    Keep,
}

/// Decide what `uninstall --installer <id>` removes, without changing
/// anything. `profile` is the one given on the command line, for an
/// installer from before records. `removes_exe`: the uninstaller deletes the
/// exe after this, so installers that share it (the Windows setup and the
/// PowerShell script share one folder) go too. Install scripts leave the exe,
/// and two of them (for two backends) share it.
pub fn plan_uninstall(
    records: &[InstallRecord],
    id: &str,
    profile: Option<&str>,
    this_exe: Option<&Path>,
    purge: bool,
    removes_exe: bool,
    turn_off: bool,
) -> UninstallPlan {
    let own = records.iter().find(|record| record.id == id);
    let leaving_exe = own.map(|record| record.bin.as_path()).or(this_exe);
    let same_exe = |bin: &Path| removes_exe && leaving_exe.is_some_and(|exe| same_path(exe, bin));
    let mut remove_records = Vec::new();
    let mut remaining = Vec::new();
    for record in records {
        if record.id == id || same_exe(&record.bin) {
            remove_records.push(record.id.clone());
        } else if record.bin.exists() {
            remaining.push(record.clone());
        } else {
            // Its exe is gone: that installer was removed without telling us.
            remove_records.push(record.id.clone());
        }
    }
    let profile = profile
        .map(str::to_owned)
        .or_else(|| own.and_then(|record| record.profile.clone()))
        .map(|name| {
            let shared = remaining
                .iter()
                .any(|record| record.profile.as_deref() == Some(name.as_str()));
            // A user who turns the connection off means it, even when another
            // install set up the same profile: it is one connection. That
            // install's next `install` or `login` turns it back on.
            let action = match (shared, purge) {
                (true, false) if turn_off => ProfileAction::TurnOff,
                (true, _) => ProfileAction::Keep,
                (false, true) => ProfileAction::Delete,
                (false, false) => ProfileAction::TurnOff,
            };
            (name, action)
        });
    UninstallPlan {
        profile,
        remaining,
        remove_records,
    }
}

fn same_path(a: &Path, b: &Path) -> bool {
    if cfg!(windows) {
        a.to_string_lossy().to_lowercase() == b.to_string_lossy().to_lowercase()
    } else {
        a == b
    }
}

/// `uninstall --installer <id> [--purge]`.
pub fn uninstall(
    id: &str,
    profile: Option<&str>,
    purge: bool,
    removes_exe: bool,
    turn_off: bool,
) -> Result<()> {
    let dir = installs_dir()?;
    let records = read_all_in(&dir)?;
    let this_exe = crate::update::current_exe();
    let plan = plan_uninstall(
        &records,
        id,
        profile,
        this_exe.as_deref(),
        purge,
        removes_exe,
        turn_off,
    );

    match &plan.profile {
        Some((name, ProfileAction::Delete)) => crate::cli::install::purge_profile(name)?,
        Some((name, ProfileAction::TurnOff)) => disable(name)?,
        Some((name, ProfileAction::Keep)) => {
            println!("Kept profile '{name}': another SealGate install uses it.")
        }
        None => {}
    }
    for gone in &plan.remove_records {
        let path = record_path(&dir, gone);
        if let Err(error) = std::fs::remove_file(&path) {
            if error.kind() != std::io::ErrorKind::NotFound {
                warn!(%error, path = %path.display(), "could not remove an install record");
            }
        }
    }

    if let Some(next) = plan.remaining.first() {
        // The service moves when it runs an exe that no remaining install
        // uses: one that is going away, or an install script's exe that
        // stays on disk but that nothing updates any more.
        let unit = platform::unit_definition().unwrap_or(None);
        let runs_leaving = match &unit {
            Some(unit) => plan
                .remove_records
                .iter()
                .filter_map(|gone| records.iter().find(|record| &record.id == gone))
                .map(|record| record.bin.clone())
                .chain(this_exe)
                .any(|exe| {
                    crate::cli::update::unit_runs(unit, &exe)
                        && !plan
                            .remaining
                            .iter()
                            .any(|record| same_path(&record.bin, &exe))
                }),
            None => true,
        };
        if runs_leaving {
            // An install script's exe stays on disk: when the next install's
            // exe is too old to serve profiles (an old app bundle that cannot
            // be updated), the service stays on this exe instead.
            hand_over(next, !removes_exe)?;
        }
        println!(
            "Another SealGate install remains ({}), so the service keeps running.",
            plan.remaining
                .iter()
                .map(|record| record.id.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        );
        return Ok(());
    }

    platform::uninstall()?;
    let names = paths::profile_names().unwrap_or_default();
    crate::cli::install::remove_all_state(&names)?;
    println!("No other SealGate install remains, so the service is stopped.");
    if purge {
        crate::cli::install::purge_outside_profiles()?;
    }
    Ok(())
}

/// Register the service with another installer's exe, which then serves
/// every profile. An exe older than this one (an install from before
/// profiles) is first brought up to date: it could not read the profiles.
/// `may_stay`: the exe the service runs stays on disk, so when the other exe
/// is still too old, the service stays where it is.
fn hand_over(next: &InstallRecord, may_stay: bool) -> Result<()> {
    let version = bring_up_to_date(next).unwrap_or_else(|error| {
        warn!(error = %format!("{error:#}"), bin = %next.bin.display(), "could not update the other install's exe");
        None
    });
    let current = version.as_deref().is_some_and(|v| {
        crate::update::compare_versions(v, crate::DAEMON_VERSION) != std::cmp::Ordering::Less
    });
    if may_stay && !current {
        info!(installer = %next.id, bin = %next.bin.display(), "the other install's exe is too old to serve profiles: the service stays");
        return Ok(());
    }
    info!(installer = %next.id, bin = %next.bin.display(), "moving the service to another install");
    let status = std::process::Command::new(&next.bin)
        .arg("install")
        .status()
        .with_context(|| format!("starting {}", next.bin.display()))?;
    if !status.success() {
        return Err(anyhow!(
            "{} install failed ({status}); run it yourself to start the service again",
            next.bin.display()
        ));
    }
    Ok(())
}

/// The record of the setup program whose exe this is, for a plain
/// `uninstall` from it. The 0.6.26 setup's uninstaller runs a plain
/// `uninstall` (and `uninstall --purge`); once [`adopt_legacy`] brought its
/// exe up to date, that removes only the setup's part. Install scripts are
/// not matched: a person who types `uninstall` means the whole service.
pub fn setup_for_exe(exe: &Path) -> Option<String> {
    let records = read_all_in(&installs_dir().ok()?).ok()?;
    setup_for_exe_in(&records, exe)
}

fn setup_for_exe_in(records: &[InstallRecord], exe: &Path) -> Option<String> {
    records
        .iter()
        .find(|record| record.id.ends_with("-setup") && same_path(&record.bin, exe))
        .map(|record| record.id.clone())
}

/// Where an install from before records keeps its exe, for `profile`.
/// `unit_runs`: whether the service runs an exe. The desktop app counts
/// only then: it is installed for much more than the tunnel.
fn legacy_installs(
    profile: &str,
    home: &Path,
    local_app_data: Option<&Path>,
    program_files: Option<&Path>,
    windows: bool,
    exists: &dyn Fn(&Path) -> bool,
    unit_runs: &dyn Fn(&Path) -> bool,
) -> Vec<(String, PathBuf)> {
    let mut found = Vec::new();
    let mut desktops = Vec::new();
    if windows {
        if let Some(lad) = local_app_data {
            let folder = win_join(lad, r"Programs\sealgate-stdiod");
            let exe = win_join(&folder, "sealgate-stdiod.exe");
            if exists(&exe) {
                // The 0.6.26 setups and the PowerShell script share this
                // folder. Only a setup leaves an uninstaller in it.
                let setup = match profile {
                    "beeper" => Some("beeper-setup"),
                    "release" => Some("gateway-setup"),
                    "beeper-demo" => Some("beeper-demo-setup"),
                    _ => None,
                };
                let id = match setup {
                    Some(id) if exists(&win_join(&folder, "unins000.exe")) => id.to_owned(),
                    _ => format!("oneliner-{profile}"),
                };
                found.push((id, exe));
            }
            desktops.push(win_join(
                lad,
                r"Programs\SealGate\resources\bin\sealgate-stdiod.exe",
            ));
        }
        if let Some(pf) = program_files {
            desktops.push(win_join(pf, r"SealGate\resources\bin\sealgate-stdiod.exe"));
        }
    } else {
        let exe = home.join(".local/bin/sealgate-stdiod");
        if exists(&exe) {
            found.push((format!("oneliner-{profile}"), exe));
        }
        desktops.push(PathBuf::from(
            "/Applications/SealGate.app/Contents/Resources/bin/sealgate-stdiod",
        ));
        desktops
            .push(home.join("Applications/SealGate.app/Contents/Resources/bin/sealgate-stdiod"));
        desktops.push(home.join(".local/share/sealgate/bin/sealgate-stdiod"));
    }
    // The desktop app connects only to the release backend.
    if profile == "release" {
        if let Some(exe) = desktops
            .into_iter()
            .find(|exe| exists(exe) && unit_runs(exe))
        {
            found.push(("desktop".to_owned(), exe));
        }
    }
    found
}

/// A Windows path under `base`, built the same on every platform (the tests
/// run everywhere).
fn win_join(base: &Path, rest: &str) -> PathBuf {
    PathBuf::from(format!(
        r"{}\{rest}",
        base.to_string_lossy().trim_end_matches('\\')
    ))
}

/// Record the installs from before records that used the root sign-in that
/// just moved into `profile`, so an uninstaller sees that they still use it,
/// and bring their exe up to date. Installs that have a record are left alone.
pub fn adopt_legacy(profile: &str) -> Result<()> {
    let dir = installs_dir()?;
    let records = read_all_in(&dir)?;
    let unit = platform::unit_definition().unwrap_or(None);
    let unit_runs = |exe: &Path| {
        unit.as_deref()
            .is_some_and(|unit| crate::cli::update::unit_runs(unit, exe))
    };
    let home = dirs::home_dir().unwrap_or_default();
    let lad = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
    let pf = std::env::var_os("ProgramFiles").map(PathBuf::from);
    let found = legacy_installs(
        profile,
        &home,
        lad.as_deref(),
        pf.as_deref(),
        cfg!(windows),
        &|path: &Path| path.exists(),
        &unit_runs,
    );
    for (id, bin) in found {
        if records.iter().any(|record| record.id == id) {
            continue;
        }
        // A new setup or install script puts its exe in place before it runs
        // it, and then records itself: an exe at this version is not an old
        // install. The desktop app is found by the service that runs it, and
        // an updated app records itself only when the tunnel is turned on.
        let version = exe_version(&bin);
        if id != "desktop"
            && version.as_deref().is_some_and(|v| {
                crate::update::compare_versions(v, crate::DAEMON_VERSION)
                    != std::cmp::Ordering::Less
            })
        {
            continue;
        }
        let mut record = InstallRecord {
            id,
            profile: Some(profile.to_owned()),
            bin,
            version,
            installed_at: None,
        };
        match bring_up_to_date(&record) {
            Ok(version) => record.version = version,
            Err(error) => warn!(
                error = %format!("{error:#}"),
                bin = %record.bin.display(),
                "could not update the exe of an older install"
            ),
        }
        info!(installer = %record.id, profile, bin = %record.bin.display(), "recorded an install from before profiles");
        write(&dir, &record)?;
    }
    Ok(())
}

/// The version an exe reports, from `--version` ("sealgate-stdiod 0.6.26").
fn exe_version(exe: &Path) -> Option<String> {
    let output = std::process::Command::new(exe)
        .arg("--version")
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&output.stdout);
    text.split_whitespace().last().map(str::to_owned)
}

/// Whether this exe may put itself in place of `exe`. Not inside a macOS app
/// bundle (it would break the app's signature), and not the desktop app's
/// copy on Linux, which the app writes back from its bundle on every start.
fn may_replace(exe: &Path) -> bool {
    let text = exe
        .to_string_lossy()
        .replace('\\', "/")
        .to_ascii_lowercase();
    !text.contains(".app/contents/") && !text.contains("/.local/share/sealgate/bin/")
}

/// Put this exe in place of `record.bin` when that one is older. An exe from
/// before profiles reads only the root sign-in, which is gone once it moved
/// into a profile. Returns the version the record's exe now has.
fn bring_up_to_date(record: &InstallRecord) -> Result<Option<String>> {
    let ours = crate::DAEMON_VERSION;
    let Some(this_exe) = crate::update::current_exe() else {
        return Ok(None);
    };
    if same_path(&this_exe, &record.bin) {
        return Ok(Some(ours.to_owned()));
    }
    let theirs = record.version.clone().or_else(|| exe_version(&record.bin));
    if theirs
        .as_deref()
        .is_some_and(|v| crate::update::compare_versions(v, ours) != std::cmp::Ordering::Less)
    {
        return Ok(theirs);
    }
    if !may_replace(&record.bin) {
        return Ok(theirs);
    }
    let bytes =
        std::fs::read(&this_exe).with_context(|| format!("reading {}", this_exe.display()))?;
    crate::cli::update::replace_binary(&record.bin, &bytes)?;
    info!(bin = %record.bin.display(), from = ?theirs, to = ours, "updated the exe of another install");
    Ok(Some(ours.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(id: &str, profile: &str, bin: &Path) -> InstallRecord {
        InstallRecord {
            id: id.into(),
            profile: Some(profile.into()),
            bin: bin.into(),
            version: None,
            installed_at: None,
        }
    }

    /// An exe path that exists, so the record counts as installed.
    fn existing_exe(tag: &str) -> PathBuf {
        let path =
            std::env::temp_dir().join(format!("stdiod-installs-{tag}-{}", std::process::id()));
        std::fs::write(&path, b"").unwrap();
        path
    }

    #[test]
    fn the_last_install_deletes_or_turns_off_its_profile() {
        let beeper = existing_exe("last");
        let records = [record("beeper", "beeper", &beeper)];
        let plan = plan_uninstall(&records, "beeper", None, None, true, true, false);
        assert_eq!(plan.profile, Some(("beeper".into(), ProfileAction::Delete)));
        assert!(plan.remaining.is_empty());
        let plan = plan_uninstall(&records, "beeper", None, None, false, true, false);
        assert_eq!(
            plan.profile,
            Some(("beeper".into(), ProfileAction::TurnOff))
        );
    }

    #[test]
    fn another_install_keeps_the_service() {
        let beeper = existing_exe("beeper");
        let desktop = existing_exe("desktop");
        let records = [
            record("beeper", "beeper", &beeper),
            record("desktop", "release", &desktop),
        ];
        let plan = plan_uninstall(&records, "beeper", None, None, true, true, false);
        assert_eq!(plan.profile, Some(("beeper".into(), ProfileAction::Delete)));
        assert_eq!(plan.remaining.len(), 1);
        assert_eq!(plan.remaining[0].id, "desktop");
        assert_eq!(plan.remove_records, vec!["beeper".to_string()]);
    }

    #[test]
    fn a_profile_another_install_uses_is_kept() {
        let script = existing_exe("script");
        let desktop = existing_exe("desktop-shared");
        let records = [
            record("desktop", "release", &desktop),
            record("oneliner", "release", &script),
        ];
        let plan = plan_uninstall(&records, "desktop", None, None, true, true, false);
        assert_eq!(plan.profile, Some(("release".into(), ProfileAction::Keep)));
    }

    #[test]
    fn installs_that_share_the_leaving_exe_go_with_it() {
        // The Windows setup and the PowerShell script share one folder.
        let shared = existing_exe("shared");
        let desktop = existing_exe("desktop-other");
        let records = [
            record("beeper-oneliner", "beeper", &shared),
            record("beeper-setup", "beeper", &shared),
            record("desktop", "release", &desktop),
        ];
        let plan = plan_uninstall(&records, "beeper-setup", None, None, true, true, false);
        assert_eq!(
            plan.remove_records,
            vec!["beeper-oneliner".to_string(), "beeper-setup".to_string()]
        );
        assert_eq!(plan.profile, Some(("beeper".into(), ProfileAction::Delete)));
        assert_eq!(plan.remaining[0].id, "desktop");
    }

    #[test]
    fn install_scripts_that_share_an_exe_they_keep_stay() {
        let shared = existing_exe("scripts");
        let records = [
            record("oneliner-beeper", "beeper", &shared),
            record("oneliner-release", "release", &shared),
        ];
        let plan = plan_uninstall(&records, "oneliner-beeper", None, None, false, false, false);
        assert_eq!(plan.remove_records, vec!["oneliner-beeper".to_string()]);
        assert_eq!(plan.remaining[0].id, "oneliner-release");
        assert_eq!(
            plan.profile,
            Some(("beeper".into(), ProfileAction::TurnOff))
        );
    }

    #[test]
    fn a_record_whose_exe_is_gone_does_not_count() {
        let beeper = existing_exe("alive");
        let records = [
            record("beeper", "beeper", &beeper),
            record(
                "desktop",
                "release",
                Path::new("/nonexistent/sealgate-stdiod"),
            ),
        ];
        let plan = plan_uninstall(&records, "beeper", None, None, false, true, false);
        assert!(plan.remaining.is_empty());
        assert!(plan.remove_records.contains(&"desktop".to_string()));
    }

    #[test]
    fn an_installer_without_a_record_names_its_profile() {
        let desktop = existing_exe("norecord");
        let records = [record("desktop", "release", &desktop)];
        let plan = plan_uninstall(&records, "beeper", Some("beeper"), None, true, true, false);
        assert_eq!(plan.profile, Some(("beeper".into(), ProfileAction::Delete)));
        assert_eq!(plan.remaining.len(), 1);
    }

    fn legacy(
        profile: &str,
        windows: bool,
        files: &[&str],
        unit: Option<&str>,
    ) -> Vec<(String, String)> {
        let home = Path::new("/home/u");
        let lad = Path::new(r"C:\Users\u\AppData\Local");
        let exists = |p: &Path| files.iter().any(|f| Path::new(f) == p);
        let runs = |p: &Path| unit.is_some_and(|u| Path::new(u) == p);
        legacy_installs(profile, home, Some(lad), None, windows, &exists, &runs)
            .into_iter()
            .map(|(id, bin)| (id, bin.to_string_lossy().into_owned()))
            .collect()
    }

    #[test]
    fn old_installs_are_found_where_they_kept_their_exe() {
        let script = r"C:\Users\u\AppData\Local\Programs\sealgate-stdiod\sealgate-stdiod.exe";
        let uninstaller = r"C:\Users\u\AppData\Local\Programs\sealgate-stdiod\unins000.exe";
        let app = r"C:\Users\u\AppData\Local\Programs\SealGate\resources\bin\sealgate-stdiod.exe";
        assert_eq!(
            legacy("beeper", true, &[script], None),
            [("oneliner-beeper".into(), script.into())]
        );
        assert_eq!(
            legacy("beeper", true, &[script, uninstaller], None),
            [("beeper-setup".into(), script.into())]
        );
        assert_eq!(
            legacy("release", true, &[script, uninstaller], None),
            [("gateway-setup".into(), script.into())]
        );
        // The desktop app counts only for release, and only when the service runs it.
        assert!(legacy("release", true, &[app], None).is_empty());
        assert!(legacy("beeper", true, &[app], Some(app)).is_empty());
        assert_eq!(
            legacy("release", true, &[app], Some(app)),
            [("desktop".into(), app.into())]
        );
        assert_eq!(
            legacy(
                "release",
                false,
                &["/home/u/.local/bin/sealgate-stdiod"],
                None
            ),
            [(
                "oneliner-release".into(),
                "/home/u/.local/bin/sealgate-stdiod".into()
            )]
        );
        assert!(legacy("release", false, &[], None).is_empty());
    }

    #[test]
    fn a_plain_uninstall_from_a_setup_exe_is_that_setup() {
        let exe = existing_exe("setup-exe");
        let records = [
            record("oneliner-beeper", "beeper", &exe),
            record("beeper-setup", "beeper", &exe),
        ];
        assert_eq!(
            setup_for_exe_in(&records, &exe).as_deref(),
            Some("beeper-setup")
        );
        assert_eq!(setup_for_exe_in(&records[..1], &exe), None);
    }

    #[test]
    fn app_bundles_are_never_replaced() {
        assert!(!may_replace(Path::new(
            "/Applications/SealGate.app/Contents/Resources/bin/sealgate-stdiod"
        )));
        assert!(!may_replace(Path::new(
            "/home/u/.local/share/sealgate/bin/sealgate-stdiod"
        )));
        assert!(may_replace(Path::new("/home/u/.local/bin/sealgate-stdiod")));
        assert!(may_replace(Path::new(
            r"C:\Users\u\AppData\Local\Programs\SealGate\resources\bin\sealgate-stdiod.exe"
        )));
    }

    #[test]
    fn records_round_trip() {
        let dir = std::env::temp_dir().join(format!("stdiod-installs-rt-{}", std::process::id()));
        let record = record(
            "desktop",
            "release",
            Path::new("/Applications/SealGate.app/x"),
        );
        write(&dir, &record).unwrap();
        assert_eq!(read_all_in(&dir).unwrap(), vec![record]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn turning_off_a_shared_profile_turns_it_off() {
        let app = existing_exe("off-app");
        let cli = existing_exe("off-cli");
        let records = [
            record("desktop", "release", &app),
            record("oneliner-release", "release", &cli),
        ];
        let off = plan_uninstall(&records, "desktop", None, None, false, false, true);
        assert_eq!(
            off.profile,
            Some(("release".into(), ProfileAction::TurnOff))
        );
        assert_eq!(off.remaining.len(), 1);
        let gone = plan_uninstall(&records, "desktop", None, None, false, false, false);
        assert_eq!(gone.profile, Some(("release".into(), ProfileAction::Keep)));
    }
}
