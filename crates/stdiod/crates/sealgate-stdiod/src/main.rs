//! `sealgate-stdiod` - SealGate stdiod daemon.
//!
//! Bridges local stdio MCP server subprocesses to the SealGate backend
//! over a WebSocket tunnel. v1 MVP scope: connect, receive desired state,
//! spawn subprocesses, forward MCP frames. Reconnect / heartbeat / install
//! are deferred to v1.1 per the design in
//! `stdiod/ARCHITECTURE.md`.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use clap::{Parser, Subcommand};

mod auth;
mod child_diagnostics;
mod cli;
mod config;
mod daemon;
mod daemon_auth;
mod daemon_backoff;
mod daemon_profiles;
mod env_store;
mod http;
mod installs;
mod machine_id;
mod paths;
mod platform;
mod power;
mod proc;
mod process_shutdown;
mod profiles;
mod secure_file;
mod setup;
mod state;
mod supervisor;
mod tunnel;
mod update;

/// The daemon's reported release version.
///
/// Stamped by `build.rs` from the desktop app's `packages/desktop/package.json`
/// (or the `SEALGATE_DAEMON_VERSION` override), falling back to the crate
/// version. Announced as `client_version` in the tunnel handshake and
/// device-authorization request, and shown on the dashboard's Devices page - so
/// it tracks the shipped release rather than the pinned `0.0.1` workspace version.
pub const DAEMON_VERSION: &str = env!("SEALGATE_DAEMON_VERSION");

/// SealGate stdiod daemon and CLI.
#[derive(Debug, Parser)]
#[command(version = DAEMON_VERSION, about, long_about = None)]
struct Cli {
    #[command(subcommand)]
    command: Command,
    /// The backend profile to act on. Optional when this computer has one
    /// profile, and for login, which names the profile after `--backend`.
    #[arg(long, global = true, value_parser = paths::validate_profile)]
    profile: Option<String>,
    /// For the Windows setup program, which runs a step in the background and
    /// follows it through files (src/setup/stepio.rs): exit (code 130) as soon
    /// as this file exists.
    #[arg(long, global = true, hide = true)]
    stop_file: Option<std::path::PathBuf>,
    /// Write everything this command prints to this file (Windows).
    #[arg(long, global = true, hide = true)]
    output_file: Option<std::path::PathBuf>,
    /// Write this command's exit code to this file when it ends, however it ends.
    #[arg(long, global = true, hide = true)]
    exit_code_file: Option<std::path::PathBuf>,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Run the daemon in the foreground. v1 MVP entry point.
    Run(daemon_auth::RunArgs),
    /// Authorize this device in a browser and persist its client credential.
    Login(cli::login::LoginArgs),
    /// Revoke the current client credential and remove local account bindings.
    Logout(cli::logout::LogoutArgs),
    /// Register the OS supervisor unit (macOS LaunchAgent) so the daemon
    /// starts at login and is restarted on crash. Requires `login` first.
    Install(cli::install::InstallArgs),
    /// Stop and remove the OS supervisor unit. Pass `--purge` to also
    /// delete the persisted config and logs.
    Uninstall(cli::install::UninstallArgs),
    /// Restart the running daemon in place, without re-registering the
    /// supervisor unit or touching credentials.
    Restart(cli::install::RestartArgs),
    /// Print a one-shot summary of daemon health (supervisor unit
    /// status, connection state, and currently-running child servers).
    Status(cli::status::StatusArgs),
    /// Print the daemon log. Pass `--follow` to tail in real time.
    Logs(cli::logs::LogsArgs),
    /// Update this binary to the newest release on its channel and restart
    /// the daemon. For a binary the install scripts or the Windows setup
    /// program placed; the desktop app's copy updates with the app. `--check` only reports (exit 10 when
    /// an update is available).
    Update(cli::update::UpdateArgs),
    /// Keep this computer awake while plugged in (Windows only): `on`, `off`,
    /// or `auto` (follow the dashboard). Without a value, print the current
    /// state.
    KeepAwake(cli::keep_awake::KeepAwakeArgs),
    /// Register, list, or remove stdio_tunnel servers for this device.
    #[command(subcommand)]
    Server(cli::server::ServerCommand),
    /// List the backend profiles this computer is signed in to.
    Profiles(profiles::ProfilesArgs),
    /// The Beeper setup steps (install Beeper, Allow, register), one per
    /// command, for the Windows installer and the install scripts.
    #[command(subcommand)]
    Setup(setup::SetupCommand),
}

/// Best-effort open of the daemon log file (create + append) for the hidden
/// Windows Scheduled Task, which has no stderr to capture. Falls back to stderr
/// when `None`.
#[cfg(target_os = "windows")]
fn open_daemon_log() -> Option<std::fs::File> {
    let path = paths::daemon_log_file().ok()?;
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .ok()
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let mut cli = Cli::parse();
    if let Some(path) = &cli.output_file {
        if let Err(e) = setup::stepio::redirect_output(path) {
            eprintln!("could not write output to {}: {e}", path.display());
        }
    }
    if let Some(path) = cli.exit_code_file.clone() {
        setup::stepio::set_exit_code_file(path);
    }
    if let Some(path) = cli.stop_file.clone() {
        setup::stepio::watch_stop_file(path);
    }

    // Run by the Windows setup program (--output-file), the output is what
    // the wizard shows the person: the step's own messages, plus logs only
    // when something goes wrong, without terminal colour codes. Every command
    // but the daemon prints the same: its own messages and warnings, since a
    // person (or an install script) reads them in a terminal. The daemon's
    // log keeps the detail. RUST_LOG overrides both.
    let for_setup_program = cli.output_file.is_some();
    let is_daemon = matches!(cli.command, Command::Run(_));
    let make_filter = || {
        let default = if is_daemon {
            "info,sealgate_stdiod=debug"
        } else {
            "warn"
        };
        tracing_subscriber::EnvFilter::try_from_default_env()
            .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new(default))
    };

    // The `run` daemon on Windows runs under a hidden Scheduled Task with no
    // stderr capture (unlike the macOS plist's StandardErrorPath), so it must
    // write its own log file. Every other path logs to stderr so the Electron
    // app (which spawns login/install/uninstall/status) still sees output.
    #[cfg(target_os = "windows")]
    let daemon_log: Option<std::fs::File> = if matches!(cli.command, Command::Run(_)) {
        open_daemon_log()
    } else {
        None
    };
    #[cfg(not(target_os = "windows"))]
    let daemon_log: Option<std::fs::File> = None;

    match daemon_log {
        Some(file) => tracing_subscriber::fmt()
            .with_env_filter(make_filter())
            .with_ansi(false)
            .with_writer(move || file.try_clone().expect("clone daemon log handle"))
            .init(),
        None => tracing_subscriber::fmt()
            .with_env_filter(make_filter())
            .with_ansi(!for_setup_program)
            .with_writer(std::io::stderr)
            .init(),
    }

    // A sign-in that a client from before profiles left in the config root
    // moves into its profile before anything reads it.
    profiles::migrate_root_logged();
    let result = match select_profile(&cli) {
        Ok(profile) => {
            cli.profile = profile;
            run_command(cli).await
        }
        Err(error) => Err(error),
    };
    // With an exit-code file, every way out records its code, errors included.
    if setup::stepio::has_exit_code_file() {
        match result {
            Ok(()) => setup::stepio::exit(0),
            Err(e) => {
                eprintln!("Error: {e:?}");
                setup::stepio::exit(1)
            }
        }
    }
    result
}

/// The profile a command acts on, or `None` for a command about the whole
/// installation (install, update, logs, the daemon itself).
fn select_profile(cli: &Cli) -> anyhow::Result<Option<String>> {
    use setup::SetupCommand;
    let exists = |name: &str| -> anyhow::Result<bool> {
        Ok(paths::profile_dir(name)?.join("config.toml").try_exists()?)
    };
    let backend_profile = |backend: Option<&str>| -> anyhow::Result<Option<String>> {
        backend.map(profiles::profile_for_backend).transpose()
    };
    match (&cli.command, &cli.profile) {
        // Login may create the profile; signed-in reports a missing one.
        (Command::Login(args), profile) => {
            let profile = match (profile, backend_profile(args.backend.as_deref())?) {
                (Some(profile), _) => profile.clone(),
                (None, Some(profile)) => profile,
                (None, None) => profiles::only_profile()?.ok_or_else(|| {
                    anyhow::anyhow!("missing backend URL. Pass --backend on first login.")
                })?,
            };
            // One profile per backend: a second one would connect the same
            // device twice.
            if let Some(backend) = &args.backend {
                if let Some(other) = profiles::list()?.into_iter().find(|other| {
                    other.name != profile && config::same_backend(other.backend.as_deref(), backend)
                }) {
                    anyhow::bail!(
                        "profile '{}' is already signed in to {backend}. Use `--profile {}`.",
                        other.name,
                        other.name
                    );
                }
            }
            Ok(Some(profile))
        }
        (Command::Setup(SetupCommand::SignedIn(_)), Some(profile)) => Ok(Some(profile.clone())),
        (Command::Setup(SetupCommand::SignedIn(args)), None) => {
            match backend_profile(args.backend.as_deref())? {
                Some(profile) => Ok(Some(profile)),
                None => profiles::only_profile(),
            }
        }
        // Uninstall checks its own flags: --profile goes with --purge or
        // --installer.
        (Command::Uninstall(_), profile) => Ok(profile.clone()),
        (Command::Install(args), Some(profile)) if args.installer.is_some() => {
            if !exists(profile)? {
                anyhow::bail!("profile '{profile}' does not exist. Run `sealgate-stdiod login --profile {profile} --backend <url>` first.");
            }
            Ok(Some(profile.clone()))
        }
        (
            Command::Logout(_)
            | Command::Status(_)
            | Command::KeepAwake(_)
            | Command::Server(_)
            | Command::Setup(
                SetupCommand::Approve(_)
                | SetupCommand::Register(_)
                | SetupCommand::WaitApproved(_),
            ),
            Some(profile),
        ) => {
            if !exists(profile)? {
                anyhow::bail!("profile '{profile}' does not exist. Run `sealgate-stdiod login --profile {profile} --backend <url>`.");
            }
            Ok(Some(profile.clone()))
        }
        // Status without a profile reports every profile.
        (Command::Status(_), None) => Ok(None),
        (
            Command::Logout(_)
            | Command::KeepAwake(_)
            | Command::Server(_)
            | Command::Setup(
                SetupCommand::Approve(_)
                | SetupCommand::Register(_)
                | SetupCommand::WaitApproved(_),
            ),
            None,
        ) => profiles::only_profile(),
        (_, Some(_)) => anyhow::bail!(
            "--profile is for login, logout, status, keep-awake, server, install --installer, uninstall and the setup steps that use the sign-in"
        ),
        (_, None) => Ok(None),
    }
}

async fn run_command(cli: Cli) -> anyhow::Result<()> {
    paths::with_profile(cli.profile, async {
        match cli.command {
            Command::Run(args) => daemon_profiles::run(args).await,
            Command::Login(args) => cli::login::run(args).await,
            Command::Logout(args) => cli::logout::run(args).await,
            Command::Install(args) => cli::install::install(args),
            Command::Uninstall(args) => cli::install::uninstall(args),
            Command::Restart(args) => cli::install::restart(args),
            Command::Status(args) => cli::status::run(args),
            Command::Logs(args) => cli::logs::run(args),
            Command::Update(args) => cli::update::run(args).await,
            Command::KeepAwake(args) => cli::keep_awake::run(args),
            Command::Server(args) => {
                cli::server::run(cli::server::ServerArgs { command: args }).await
            }
            Command::Profiles(args) => profiles::run(args),
            Command::Setup(command) => setup::stepio::exit(setup::run(command).await),
        }
    })
    .await
}
