#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::{
    env,
    ffi::{OsStr, OsString},
    fs,
    path::{Component, Path, PathBuf},
};

use anyhow::{bail, Context, Result};
use rcc_core::{
    cross_bin::{tool_kind_from_multicall_name, CROSS_BIN_DIR},
    digest::file_sha256,
    layout::{launcher_path as bound_launcher_path, validate_view_binding},
    policy::{
        expand_response_files, parse_driver_query,
        prepare_invocation_with_forbidden, reject_polluting_environment,
        validate_direct_linker_arguments, validate_forbidden_path_arguments,
        validate_manifest_forbidden_arguments, DriverQuery, PreparedInvocation,
    },
    schema::{is_valid_numeric_version, version_le, LinkerFlavor},
    ToolKind, ViewManifest,
};

use crate::engine;

pub const DISPATCH_ERROR_EXIT: i32 = 78;

/// Detect a profile-bound hardlink before Clap sees the arguments. A normal
/// `rcc` invocation returns `None`; an absolute `.../launchers/<tool>` path is
/// a self-multicall entry and is fully bound by its adjacent `view.json`.
pub fn try_run_from_environment() -> Option<Result<i32>> {
    let mut arguments = env::args_os();
    let argv0 = arguments.next()?;
    let path = PathBuf::from(&argv0);
    if !path.is_absolute() || !is_bound_launcher_directory(path.parent()) {
        return None;
    }
    Some(execute_bound_launcher(
        &path,
        &arguments.collect::<Vec<_>>(),
    ))
}

fn execute_bound_launcher(
    launcher_path: &Path,
    user_arguments: &[OsString],
) -> Result<i32> {
    let tool_kind = tool_kind_from_launcher(launcher_path)?;
    let (manifest, root) = load_bound_manifest(launcher_path)?;
    validate_bound_entry(&manifest, &root, launcher_path, tool_kind)?;
    if !engine::supports(tool_kind) {
        bail!("profile selected unsupported static tool kind {tool_kind}");
    }

    let extra_forbidden =
        manifest.forbidden_env.iter().cloned().collect::<Vec<_>>();
    reject_polluting_environment(&extra_forbidden)?;
    set_hermetic_path(&root)?;

    let working_directory =
        env::current_dir().context("failed to determine working directory")?;
    let expanded = expand_response_files(user_arguments, &working_directory)?;
    // Meson probes the linker through the compiler driver before compiling
    // anything. Route the standalone query to the profile-bound LLD engine.
    if matches!(tool_kind, ToolKind::Cc | ToolKind::Cxx)
        && expanded.as_slice() == [OsString::from("-Wl,--version")]
    {
        let linker = bound_launcher_path(&manifest, ToolKind::Linker);
        return engine::run(
            ToolKind::Linker,
            linker.as_os_str(),
            &[OsString::from("--version")],
        );
    }
    if let Some(query) = parse_driver_query(&expanded)? {
        return handle_query(query, &manifest, &root, launcher_path, tool_kind);
    }

    let prepared = prepare_bound_invocation(
        &manifest,
        tool_kind,
        &expanded,
        &working_directory,
    )?;
    engine::run(tool_kind, launcher_path.as_os_str(), &prepared.arguments)
}

fn set_hermetic_path(root: &Path) -> Result<()> {
    let safe_path =
        env::join_paths([root.join(CROSS_BIN_DIR), root.join("launchers")])
            .context("failed to construct hermetic static-engine PATH")?;
    env::set_var("PATH", safe_path);
    Ok(())
}

fn tool_kind_from_launcher(path: &Path) -> Result<ToolKind> {
    let file_name =
        path.file_name().and_then(OsStr::to_str).with_context(|| {
            format!("launcher path has no UTF-8 file name: {}", path.display())
        })?;
    let file_name = if Path::new(file_name)
        .extension()
        .and_then(OsStr::to_str)
        .is_some_and(|extension| extension.eq_ignore_ascii_case("exe"))
    {
        Path::new(file_name)
            .file_stem()
            .and_then(OsStr::to_str)
            .context("launcher executable has no UTF-8 stem")?
    } else {
        file_name
    };
    tool_kind_from_multicall_name(file_name).ok_or_else(|| {
        anyhow::anyhow!("unsupported static multicall name {file_name}")
    })
}

fn is_bound_launcher_directory(parent: Option<&Path>) -> bool {
    matches!(
        parent.and_then(Path::file_name).and_then(OsStr::to_str),
        Some("launchers" | "cross-bin")
    )
}

fn load_bound_manifest(
    launcher_path: &Path,
) -> Result<(ViewManifest, PathBuf)> {
    let launcher_directory = launcher_path.parent().with_context(|| {
        format!("launcher has no parent: {}", launcher_path.display())
    })?;
    if !is_bound_launcher_directory(Some(launcher_directory)) {
        bail!(
            "launcher must be inside a launchers or cross-bin directory: {}",
            launcher_path.display()
        );
    }
    let view_directory = launcher_directory.parent().with_context(|| {
        format!(
            "launcher has no view directory: {}",
            launcher_path.display()
        )
    })?;
    validate_published_view_root(view_directory)?;
    let manifest_path = view_directory.join("view.json");
    let bytes = fs::read(&manifest_path).with_context(|| {
        format!("failed to read bound manifest {}", manifest_path.display())
    })?;
    let manifest: ViewManifest =
        serde_json::from_slice(&bytes).with_context(|| {
            format!(
                "failed to parse bound manifest {}",
                manifest_path.display()
            )
        })?;
    manifest.validate().with_context(|| {
        format!("invalid bound manifest {}", manifest_path.display())
    })?;
    validate_view_binding(&manifest).with_context(|| {
        format!("invalid view binding {}", manifest_path.display())
    })?;

    let actual_root = fs::canonicalize(view_directory).with_context(|| {
        format!("failed to resolve view root {}", view_directory.display())
    })?;
    let declared_root =
        fs::canonicalize(&manifest.root).with_context(|| {
            format!("failed to resolve declared view root {}", manifest.root)
        })?;
    if actual_root != declared_root {
        bail!(
            "manifest root {} does not match launcher view {}",
            declared_root.display(),
            actual_root.display()
        );
    }
    Ok((manifest, actual_root))
}

fn validate_published_view_root(view_directory: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(view_directory).with_context(|| {
        format!("failed to inspect view root {}", view_directory.display())
    })?;
    if !metadata.file_type().is_dir() || metadata.file_type().is_symlink() {
        bail!(
            "view root is not a regular directory: {}",
            view_directory.display()
        );
    }
    #[cfg(unix)]
    if metadata.permissions().mode() & 0o222 != 0 {
        bail!(
            "view root is not sealed for publication: {}",
            view_directory.display()
        );
    }
    Ok(())
}

fn validate_bound_entry(
    manifest: &ViewManifest,
    root: &Path,
    launcher_path: &Path,
    kind: ToolKind,
) -> Result<()> {
    let tool = manifest.tools.get(&kind).with_context(|| {
        format!("profile does not provide tool kind {kind}")
    })?;
    let declared = Path::new(&tool.path);
    if !declared.is_absolute() {
        bail!("bound tool path is not absolute: {}", declared.display());
    }
    let actual = fs::canonicalize(launcher_path).with_context(|| {
        format!("failed to resolve launcher {}", launcher_path.display())
    })?;
    let declared = fs::canonicalize(declared).with_context(|| {
        format!("failed to resolve bound tool {}", declared.display())
    })?;
    if !actual.starts_with(root) {
        bail!(
            "launcher {} is outside view root {}",
            actual.display(),
            root.display()
        );
    }
    if !declared.starts_with(root) {
        bail!(
            "bound tool {} is outside view root {}",
            declared.display(),
            root.display()
        );
    }
    let metadata = fs::symlink_metadata(&actual)?;
    if !metadata.file_type().is_file() || metadata.file_type().is_symlink() {
        bail!("bound launcher is not a regular file: {}", actual.display());
    }
    let actual_digest = file_sha256(&actual)?;
    let declared_digest = if actual == declared {
        actual_digest.clone()
    } else {
        file_sha256(&declared)?
    };
    if !actual_digest.eq_ignore_ascii_case(&tool.sha256)
        || !actual_digest.eq_ignore_ascii_case(&manifest.controller_sha256)
        || !declared_digest.eq_ignore_ascii_case(&manifest.controller_sha256)
    {
        bail!(
            "controller digest mismatch for {}: expected {}, got {}",
            actual.display(),
            manifest.controller_sha256,
            actual_digest
        );
    }
    Ok(())
}

fn prepare_bound_invocation(
    manifest: &ViewManifest,
    kind: ToolKind,
    expanded_user_arguments: &[OsString],
    working_directory: &Path,
) -> Result<PreparedInvocation> {
    let is_link = is_link_invocation(kind, expanded_user_arguments);
    if kind == ToolKind::Linker {
        return prepare_bound_linker_invocation(
            manifest,
            expanded_user_arguments,
            working_directory,
        );
    }
    validate_forbidden_path_arguments(
        expanded_user_arguments,
        &manifest.profile.forbidden_roots,
        working_directory,
    )?;
    let mut injected = manifest
        .injected_args
        .get(&kind)
        .cloned()
        .unwrap_or_default();
    if is_link {
        injected = scope_runtime_selection_arguments(injected);
    } else {
        injected.retain(|argument| !is_link_only_injected_argument(argument));
    }
    // Runtime link arguments are injected exactly once at the final bound
    // linker alias. Adding them to the compiler driver as well would make the
    // driver's self-reexec of ld64.lld/ld.lld/lld-link inject them twice.
    let forbidden = if is_link {
        manifest.runtime_contract.forbidden_link_args.as_slice()
    } else {
        &[]
    };
    prepare_invocation_with_forbidden(
        expanded_user_arguments,
        &injected,
        forbidden,
        working_directory,
    )
}

fn prepare_bound_linker_invocation(
    manifest: &ViewManifest,
    arguments: &[OsString],
    working_directory: &Path,
) -> Result<PreparedInvocation> {
    validate_forbidden_path_arguments(
        arguments,
        &manifest.profile.forbidden_roots,
        working_directory,
    )?;
    validate_manifest_forbidden_arguments(
        arguments,
        &manifest.runtime_contract.forbidden_link_args,
    )?;

    let sanitized = validate_and_sanitize_linker_binding(manifest, arguments)?;
    let is_msvc_lib_mode = manifest.profile.linker_flavor
        == LinkerFlavor::CoffMsvc
        && sanitized
            .first()
            .and_then(|argument| argument.to_str())
            .is_some_and(|argument| {
                argument.eq_ignore_ascii_case("/lib")
                    || argument.eq_ignore_ascii_case("-lib")
            });
    let mut output = if is_msvc_lib_mode {
        Vec::new()
    } else {
        let mut injected = manifest
            .injected_args
            .get(&ToolKind::Linker)
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .map(OsString::from)
            .collect::<Vec<_>>();
        injected.extend(
            manifest
                .runtime_contract
                .injected_link_args
                .iter()
                .map(OsString::from),
        );
        injected
    };
    output.extend(sanitized);
    Ok(PreparedInvocation {
        arguments: output,
        query: None,
    })
}

/// Clang's Darwin toolchain emits target-selection arguments when it invokes
/// the bound `ld64.lld` alias. They cross the same policy boundary as a direct
/// linker call, so accept only values already fixed by the view. The obsolete
/// Apple `-lto_library` plugin path is removed: integrated LLD handles LLVM
/// bitcode itself and the resource-only view deliberately carries no plugin.
fn validate_and_sanitize_linker_binding(
    manifest: &ViewManifest,
    arguments: &[OsString],
) -> Result<Vec<OsString>> {
    let mut output = Vec::with_capacity(arguments.len());
    let mut index = 0usize;
    while index < arguments.len() {
        let argument = arguments[index]
            .to_str()
            .context("linker options must be valid UTF-8")?;
        match argument {
            "-flavor" if index == 0 => {
                let value = arguments
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .context("-flavor requires a UTF-8 LLD flavor")?;
                ensure_bound_linker_flavor(manifest, value)?;
                // `bridge.cpp` sets canonical argv[0] (`lld-link` / `ld64.lld` /
                // `ld.lld`), so stripping the validated leading `-flavor` lets
                // RCC safely prepend `/libpath:` or runtime arguments ahead of
                // user arguments without breaking `lldMain`'s argv[1] check.
                index += 2;
            }
            "-lto_library" => {
                let value = arguments
                    .get(index + 1)
                    .context("-lto_library requires a path")?;
                let expected =
                    Path::new(&manifest.root).join("lib/libLTO.dylib");
                if Path::new(value) != expected {
                    bail!(
                        "linker LTO plugin path is not bound to this view: {}",
                        Path::new(value).display()
                    );
                }
                index += 2;
            }
            "-arch" => {
                let value = arguments
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .context("-arch requires a UTF-8 architecture")?;
                let expected = match manifest.profile.arch.as_str() {
                    "aarch64" => "arm64",
                    other => other,
                };
                if value != expected {
                    bail!("linker architecture {value} does not match profile {expected}");
                }
                output.extend_from_slice(&arguments[index..index + 2]);
                index += 2;
            }
            "-macosx_version_min" => {
                // Linux-hosted Clang still emits the classic ld64 flag. LLD
                // requires -platform_version. Accept versions at or above the
                // bound profile floor.
                let version = arguments
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .context("-macosx_version_min requires a UTF-8 version")?;
                let minimum = manifest
                    .profile
                    .minimum_os
                    .as_deref()
                    .context("profile has no minimum platform version")?;
                if !is_valid_numeric_version(version)
                    || !version_le(minimum, version)
                {
                    bail!("linker -macosx_version_min {version} is below profile floor {minimum}");
                }
                output.push(OsString::from("-platform_version"));
                output.push(OsString::from("macos"));
                output.push(OsString::from(version));
                output.push(OsString::from(version));
                index += 2;
            }
            "-syslibroot" => {
                let value = arguments
                    .get(index + 1)
                    .context("-syslibroot requires a path")?;
                let actual = fs::canonicalize(value).with_context(|| {
                    format!(
                        "failed to resolve linker sysroot {}",
                        Path::new(value).display()
                    )
                })?;
                let expected = fs::canonicalize(&manifest.sysroot)
                    .with_context(|| {
                        format!(
                            "failed to resolve bound sysroot {}",
                            manifest.sysroot
                        )
                    })?;
                if actual != expected {
                    bail!(
                        "linker sysroot {} does not match bound sysroot {}",
                        actual.display(),
                        expected.display()
                    );
                }
                output.extend_from_slice(&arguments[index..index + 2]);
                index += 2;
            }
            "--sysroot" | "-sysroot" => {
                let value = arguments
                    .get(index + 1)
                    .with_context(|| format!("{argument} requires a path"))?;
                ensure_bound_linker_sysroot(manifest, Path::new(value))?;
                output.extend_from_slice(&arguments[index..index + 2]);
                index += 2;
            }
            value
                if value.starts_with("--sysroot=")
                    || value.starts_with("-sysroot=") =>
            {
                let path = value
                    .split_once('=')
                    .map(|(_, path)| path)
                    .context("linker --sysroot= requires a path")?;
                ensure_bound_linker_sysroot(manifest, Path::new(path))?;
                output.push(arguments[index].clone());
                index += 1;
            }
            "-platform_version" => {
                let values = arguments
                    .get(index + 1..index + 4)
                    .context("-platform_version requires platform, minimum, and SDK versions")?;
                let platform = values[0]
                    .to_str()
                    .context("linker platform must be UTF-8")?;
                let minimum = values[1]
                    .to_str()
                    .context("minimum platform version must be UTF-8")?;
                let sdk = values[2]
                    .to_str()
                    .context("SDK platform version must be UTF-8")?;
                let expected_platform = manifest.profile.os.as_str();
                let profile_minimum = manifest
                    .profile
                    .minimum_os
                    .as_deref()
                    .context("profile has no minimum platform version")?;
                if platform != expected_platform
                    || !is_valid_numeric_version(minimum)
                    || !version_le(profile_minimum, minimum)
                    || !is_valid_numeric_version(sdk)
                {
                    bail!("linker platform version is not bound to the selected profile");
                }
                output.extend_from_slice(&arguments[index..index + 4]);
                index += 4;
            }
            "-m" => {
                let value = arguments
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .context("-m requires a UTF-8 linker emulation")?;
                let expected = match (manifest.profile.os.as_str(), manifest.profile.arch.as_str())
                {
                    ("linux", "x86_64") => "elf_x86_64",
                    ("linux", "aarch64") => "aarch64linux",
                    ("windows", "x86_64") => "i386pep",
                    ("windows", "aarch64") => "arm64pe",
                    (os, arch) => bail!(
                        "no bound linker emulation for {os}/{arch}; linker -m {value} is not allowed"
                    ),
                };
                if value != expected {
                    bail!("linker emulation {value} does not match profile {expected}");
                }
                output.extend_from_slice(&arguments[index..index + 2]);
                index += 2;
            }
            "--dynamic-linker" | "-dynamic-linker" => {
                let value = arguments
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .context("-dynamic-linker requires a UTF-8 path")?;
                ensure_bound_dynamic_linker(manifest, value)?;
                output.extend_from_slice(&arguments[index..index + 2]);
                index += 2;
            }
            value
                if value.starts_with("--dynamic-linker=")
                    || value.starts_with("-dynamic-linker=") =>
            {
                let path = value
                    .split_once('=')
                    .map(|(_, path)| path)
                    .context("linker -dynamic-linker= requires a path")?;
                ensure_bound_dynamic_linker(manifest, path)?;
                output.push(arguments[index].clone());
                index += 1;
            }
            _ => {
                if let Some(machine) = msvc_machine_value(argument) {
                    ensure_bound_msvc_machine(manifest, machine)?;
                    output.push(arguments[index].clone());
                    index += 1;
                    continue;
                }
                validate_direct_linker_arguments(&arguments[index..index + 1])?;
                output.push(arguments[index].clone());
                index += 1;
            }
        }
    }
    Ok(output)
}

fn ensure_bound_linker_flavor(
    manifest: &ViewManifest,
    flavor: &str,
) -> Result<()> {
    let matches_profile = match manifest.profile.linker_flavor {
        LinkerFlavor::CoffMsvc => flavor.eq_ignore_ascii_case("link"),
        LinkerFlavor::MachO => {
            flavor.eq_ignore_ascii_case("darwin")
                || flavor.eq_ignore_ascii_case("ld64")
                || flavor.eq_ignore_ascii_case("ld64.lld")
        }
        LinkerFlavor::Elf | LinkerFlavor::CoffGnu => {
            flavor.eq_ignore_ascii_case("gnu")
                || flavor.eq_ignore_ascii_case("ld")
                || flavor.eq_ignore_ascii_case("ld.lld")
        }
    };
    if !matches_profile {
        bail!(
            "linker flavor {flavor} does not match profile {}",
            manifest.profile.profile_id
        );
    }
    Ok(())
}

fn msvc_machine_value(argument: &str) -> Option<&str> {
    for prefix in ["/machine:", "-machine:"] {
        if let Some(head) = argument.get(..prefix.len()) {
            if head.eq_ignore_ascii_case(prefix) {
                return argument.get(prefix.len()..);
            }
        }
    }
    None
}

fn ensure_bound_msvc_machine(
    manifest: &ViewManifest,
    machine: &str,
) -> Result<()> {
    if manifest.profile.linker_flavor != LinkerFlavor::CoffMsvc {
        bail!(
            "linker option /machine:{machine} is only valid for MSVC profiles"
        );
    }
    let matches_profile = match manifest.profile.arch.as_str() {
        "x86_64" => {
            machine.eq_ignore_ascii_case("x64")
                || machine.eq_ignore_ascii_case("amd64")
        }
        "aarch64" => machine.eq_ignore_ascii_case("arm64"),
        _ => false,
    };
    if !matches_profile {
        bail!(
            "linker machine {machine} does not match profile {}",
            manifest.profile.arch
        );
    }
    Ok(())
}

fn ensure_bound_linker_sysroot(
    manifest: &ViewManifest,
    value: &Path,
) -> Result<()> {
    let actual = fs::canonicalize(value).with_context(|| {
        format!("failed to resolve linker sysroot {}", value.display())
    })?;
    let expected = fs::canonicalize(&manifest.sysroot).with_context(|| {
        format!("failed to resolve bound sysroot {}", manifest.sysroot)
    })?;
    if actual != expected {
        bail!(
            "linker sysroot {} does not match bound sysroot {}",
            actual.display(),
            expected.display()
        );
    }
    Ok(())
}

fn ensure_bound_dynamic_linker(
    manifest: &ViewManifest,
    value: &str,
) -> Result<()> {
    let expected = manifest
        .profile
        .dynamic_loader
        .as_deref()
        .with_context(|| {
            format!(
                "profile {} has no dynamic loader; -dynamic-linker is not allowed",
                manifest.profile.profile_id
            )
        })?;
    if value != expected {
        bail!("linker dynamic interpreter {value} does not match profile {expected}");
    }
    Ok(())
}

fn is_link_only_injected_argument(argument: &str) -> bool {
    argument.starts_with("--ld-path=")
        || argument.starts_with("/clang:--ld-path=")
        || (argument.starts_with("-l") && argument.len() > 2)
        || is_runtime_selection_argument(argument)
}

fn is_runtime_selection_argument(argument: &str) -> bool {
    argument.starts_with("--rtlib=")
        || argument.starts_with("-rtlib=")
        || argument.starts_with("-unwindlib=")
        || argument.starts_with("--unwindlib=")
}

/// Clang only reads the runtime library selection when it adds default
/// libraries or startfiles itself. Consumers such as rustc link with
/// `-nodefaultlibs`, and whether a given selection is still read then depends
/// on the target driver (Linux reads `--rtlib` for crtbegin, MinGW does not).
/// Scoping them keeps the profile's choice without reporting RCC's own
/// arguments as unused.
fn scope_runtime_selection_arguments(injected: Vec<String>) -> Vec<String> {
    let (selection, mut scoped): (Vec<_>, Vec<_>) = injected
        .into_iter()
        .partition(|argument| is_runtime_selection_argument(argument));
    if !selection.is_empty() {
        scoped.push("--start-no-unused-arguments".into());
        scoped.extend(selection);
        scoped.push("--end-no-unused-arguments".into());
    }
    scoped
}

fn is_link_invocation(kind: ToolKind, arguments: &[OsString]) -> bool {
    match kind {
        ToolKind::Linker => true,
        ToolKind::Cc | ToolKind::Cxx => !arguments.iter().any(|argument| {
            let argument = argument.to_string_lossy();
            matches!(
                argument.as_ref(),
                "-c" | "-S" | "-E" | "-fsyntax-only" | "-M" | "-MM"
            ) || ["/c", "/e", "/ep", "/p", "/zs"]
                .iter()
                .any(|candidate| argument.eq_ignore_ascii_case(candidate))
        }),
        _ => false,
    }
}

fn handle_query(
    query: DriverQuery,
    manifest: &ViewManifest,
    root: &Path,
    launcher_path: &Path,
    kind: ToolKind,
) -> Result<i32> {
    match query {
        DriverQuery::DumpMachine | DriverQuery::PrintTargetTriple => {
            println!("{}", manifest.profile.clang_target);
            Ok(0)
        }
        DriverQuery::PrintResourceDir => {
            println!("{}", manifest.resource_dir);
            Ok(0)
        }
        DriverQuery::PrintSysroot => {
            println!("{}", manifest.sysroot);
            Ok(0)
        }
        DriverQuery::PrintFileName(name) => {
            println!(
                "{}",
                resolve_query_file(manifest, root, &name)?.display()
            );
            Ok(0)
        }
        DriverQuery::PrintProgramName(name) => {
            let queried_kind = tool_kind_from_program_query(&name)?;
            if !manifest.tools.contains_key(&queried_kind) {
                bail!("profile does not provide queried program {name}");
            }
            let queried = bound_launcher_path(manifest, queried_kind);
            if !queried.is_file() {
                bail!("profile launcher for {queried_kind} is missing");
            }
            println!("{}", queried.display());
            Ok(0)
        }
        DriverQuery::Version => engine::run(
            kind,
            launcher_path.as_os_str(),
            &[OsString::from("--version")],
        ),
    }
}

fn tool_kind_from_program_query(name: &str) -> Result<ToolKind> {
    let base = Path::new(name)
        .file_name()
        .and_then(OsStr::to_str)
        .context("queried program name must be UTF-8")?;
    let base = base.strip_suffix(".exe").unwrap_or(base);
    tool_kind_from_multicall_name(base)
        .ok_or_else(|| anyhow::anyhow!("unsupported program query {name}"))
}

fn resolve_query_file(
    manifest: &ViewManifest,
    root: &Path,
    name: &str,
) -> Result<PathBuf> {
    if name.is_empty()
        || Path::new(name).is_absolute()
        || Path::new(name)
            .components()
            .any(|component| !matches!(component, Component::Normal(_)))
        || Path::new(name).components().count() != 1
    {
        bail!("queried file name must be a single relative path component");
    }

    let sysroot = PathBuf::from(&manifest.sysroot);
    let resource_dir = PathBuf::from(&manifest.resource_dir);
    let mut directories = vec![
        sysroot.clone(),
        sysroot.join("lib"),
        sysroot.join("lib64"),
        sysroot.join("usr/lib"),
        sysroot.join("usr/lib64"),
        resource_dir.clone(),
        resource_dir.join("lib"),
    ];
    directories.extend(
        manifest
            .profile
            .library_roots
            .iter()
            .map(|path| root.join(path)),
    );

    let allowed_roots = [root.to_path_buf(), sysroot, resource_dir]
        .into_iter()
        .filter_map(|path| fs::canonicalize(path).ok())
        .collect::<Vec<_>>();
    for directory in directories {
        let candidate = directory.join(name);
        if let Ok(candidate) = fs::canonicalize(&candidate) {
            if candidate.is_file()
                && allowed_roots
                    .iter()
                    .any(|allowed| candidate.starts_with(allowed))
            {
                return Ok(candidate);
            }
        }
    }
    bail!("queried file {name} is not present in the selected view")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_only_static_multicall_aliases() {
        assert_eq!(
            tool_kind_from_launcher(Path::new("/view/launchers/c++.exe"))
                .unwrap(),
            ToolKind::Cxx
        );
        assert_eq!(
            tool_kind_from_launcher(Path::new("/view/launchers/ld64.lld"))
                .unwrap(),
            ToolKind::Linker
        );
        assert_eq!(
            tool_kind_from_launcher(Path::new(
                "/view/cross-bin/x86_64-unknown-linux-gnu-gcc"
            ))
            .unwrap(),
            ToolKind::Cc
        );
        assert_eq!(
            tool_kind_from_launcher(Path::new("/view/cross-bin/ranlib"))
                .unwrap(),
            ToolKind::Ranlib
        );
        assert_eq!(
            tool_kind_from_launcher(Path::new(
                "/view/cross-bin/x86_64-linux-gnu-as"
            ))
            .unwrap(),
            ToolKind::Cc
        );
        assert_eq!(
            tool_kind_from_launcher(Path::new("/view/launchers/objcopy"))
                .unwrap(),
            ToolKind::Objcopy
        );
        assert!(tool_kind_from_launcher(Path::new(
            "/view/launchers/unknown-tool"
        ))
        .is_err());
        assert!(is_bound_launcher_directory(Some(Path::new(
            "/view/cross-bin"
        ))));
        assert!(is_bound_launcher_directory(Some(Path::new(
            "/view/launchers"
        ))));
        assert!(!is_bound_launcher_directory(Some(Path::new(
            "/opt/rcc/bin"
        ))));
    }

    #[test]
    fn ordinary_controller_path_is_not_multicall() {
        let path = Path::new("/opt/rcc/bin/rcc");
        assert_ne!(
            path.parent().and_then(Path::file_name),
            Some(OsStr::new("launchers"))
        );
        assert_ne!(
            path.parent().and_then(Path::file_name),
            Some(OsStr::new(CROSS_BIN_DIR))
        );
    }

    #[test]
    fn validates_bound_platform_versions_above_floor() {
        assert!(is_valid_numeric_version("26.5"));
        assert!(!is_valid_numeric_version("26.x"));

        let manifest = test_manifest_for_profile("macos-aarch64");

        let raised = validate_and_sanitize_linker_binding(
            &manifest,
            &[
                OsString::from("-platform_version"),
                OsString::from("macos"),
                OsString::from("13.0"),
                OsString::from("27.0"),
            ],
        )
        .unwrap();
        assert_eq!(
            raised,
            vec![
                OsString::from("-platform_version"),
                OsString::from("macos"),
                OsString::from("13.0"),
                OsString::from("27.0"),
            ]
        );

        let legacy_flag = validate_and_sanitize_linker_binding(
            &manifest,
            &[
                OsString::from("-macosx_version_min"),
                OsString::from("13.0"),
            ],
        )
        .unwrap();
        assert_eq!(
            legacy_flag,
            vec![
                OsString::from("-platform_version"),
                OsString::from("macos"),
                OsString::from("13.0"),
                OsString::from("13.0"),
            ]
        );

        assert!(validate_and_sanitize_linker_binding(
            &manifest,
            &[
                OsString::from("-platform_version"),
                OsString::from("macos"),
                OsString::from("10.15"),
                OsString::from("27.0"),
            ],
        )
        .is_err());
        assert!(validate_and_sanitize_linker_binding(
            &manifest,
            &[
                OsString::from("-macosx_version_min"),
                OsString::from("10.15"),
            ],
        )
        .is_err());
    }

    #[cfg(unix)]
    #[test]
    fn writable_view_root_is_not_published() {
        let temporary = tempfile::tempdir().unwrap();
        assert!(validate_published_view_root(temporary.path()).is_err());

        fs::set_permissions(
            temporary.path(),
            fs::Permissions::from_mode(0o555),
        )
        .unwrap();
        assert!(validate_published_view_root(temporary.path()).is_ok());

        fs::set_permissions(
            temporary.path(),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
    }

    #[test]
    fn drops_linker_runtime_flags_when_not_linking() {
        assert!(is_link_only_injected_argument(
            "--ld-path=/view/launchers/ld.lld"
        ));
        assert!(is_link_only_injected_argument("--rtlib=compiler-rt"));
        assert!(is_link_only_injected_argument("-unwindlib=none"));
        assert!(!is_link_only_injected_argument(
            "--target=x86_64-unknown-linux-gnu"
        ));
        assert!(!is_link_only_injected_argument("--sysroot=/sysroot"));

        let mut injected = vec![
            "--target=x86_64-unknown-linux-gnu".to_string(),
            "--rtlib=compiler-rt".to_string(),
            "-unwindlib=none".to_string(),
            "--ld-path=/view/launchers/ld.lld".to_string(),
        ];
        injected.retain(|argument| !is_link_only_injected_argument(argument));
        assert_eq!(
            injected,
            vec!["--target=x86_64-unknown-linux-gnu".to_string()]
        );
        assert!(is_link_only_injected_argument("-lkernel32"));
        assert!(!is_link_only_injected_argument("-l"));
    }

    #[test]
    fn scopes_runtime_selection_when_linking() {
        let injected = vec![
            "--target=x86_64-pc-windows-gnu".to_string(),
            "--rtlib=compiler-rt".to_string(),
            "-lkernel32".to_string(),
            "-unwindlib=none".to_string(),
        ];
        assert_eq!(
            scope_runtime_selection_arguments(injected),
            vec![
                "--target=x86_64-pc-windows-gnu".to_string(),
                "-lkernel32".to_string(),
                "--start-no-unused-arguments".to_string(),
                "--rtlib=compiler-rt".to_string(),
                "-unwindlib=none".to_string(),
                "--end-no-unused-arguments".to_string(),
            ]
        );
        let plain = vec!["--target=aarch64-apple-darwin".to_string()];
        assert_eq!(scope_runtime_selection_arguments(plain.clone()), plain);
    }

    fn test_manifest_for_profile(profile_id: &str) -> ViewManifest {
        use std::collections::{BTreeMap, BTreeSet};

        use rcc_core::{
            registry,
            schema::{RuntimeContract, RuntimeOwnership, SCHEMA_VERSION},
        };

        let profile = registry::resolve_target_profile(profile_id)
            .unwrap()
            .clone();
        ViewManifest {
            schema_version: SCHEMA_VERSION,
            identity: "11".repeat(32),
            controller_build_sha256: "11".repeat(32),
            controller_sha256: "11".repeat(32),
            engine_build_id: "llvm-23.1.7-test".into(),
            pack_sha256: "11".repeat(32),
            external_sysroot_identity: None,
            profile: profile.clone(),
            runtime_contract: RuntimeContract {
                schema_version: SCHEMA_VERSION,
                contract_id: "native-rcc-owned".into(),
                profile_id: profile.profile_id,
                ownership: RuntimeOwnership::RccOwned,
                consumer: None,
                consumer_target: None,
                consumer_version_requirement: None,
                component_owners: BTreeMap::new(),
                injected_link_args: Vec::new(),
                forbidden_link_args: Vec::new(),
            },
            root: "/view".into(),
            tools: BTreeMap::new(),
            sysroot: "/sdk".into(),
            resource_dir: "/view/lib/clang/23".into(),
            injected_args: BTreeMap::new(),
            forbidden_env: BTreeSet::new(),
            overlay_identities: Vec::new(),
        }
    }

    #[test]
    fn windows_msvc_linker_validates_machine_option() {
        let x64 = test_manifest_for_profile("windows-x86_64-msvc");
        for accepted in ["/machine:x64", "/MACHINE:AMD64", "-machine:x64"] {
            let sanitized = validate_and_sanitize_linker_binding(
                &x64,
                &[OsString::from(accepted)],
            )
            .unwrap();
            assert_eq!(sanitized, vec![OsString::from(accepted)]);
        }
        for rejected in ["/machine:arm64", "/machine:x86", "/machine:"] {
            assert!(
                validate_and_sanitize_linker_binding(
                    &x64,
                    &[OsString::from(rejected)],
                )
                .is_err(),
                "{rejected}"
            );
        }

        let arm64 = test_manifest_for_profile("windows-aarch64-msvc");
        assert_eq!(
            validate_and_sanitize_linker_binding(
                &arm64,
                &[OsString::from("/machine:arm64")],
            )
            .unwrap(),
            vec![OsString::from("/machine:arm64")]
        );
        assert!(validate_and_sanitize_linker_binding(
            &arm64,
            &[OsString::from("/machine:x64")],
        )
        .is_err());

        let linux = test_manifest_for_profile("linux-x86_64-gnu-glibc217");
        assert!(validate_and_sanitize_linker_binding(
            &linux,
            &[OsString::from("/machine:x64")],
        )
        .is_err());
    }

    #[test]
    fn windows_msvc_linker_skips_injected_libpaths_in_lib_mode() {
        let mut manifest = test_manifest_for_profile("windows-x86_64-msvc");
        manifest
            .injected_args
            .insert(ToolKind::Linker, vec!["/libpath:/sdk/um/x64".into()]);

        let normal = prepare_bound_linker_invocation(
            &manifest,
            &[OsString::from("/machine:x64"), OsString::from("main.obj")],
            Path::new("."),
        )
        .unwrap();
        assert_eq!(
            normal.arguments,
            vec![
                OsString::from("/libpath:/sdk/um/x64"),
                OsString::from("/machine:x64"),
                OsString::from("main.obj"),
            ]
        );

        for lib_flag in ["/lib", "-lib", "/LIB"] {
            let archive = prepare_bound_linker_invocation(
                &manifest,
                &[
                    OsString::from(lib_flag),
                    OsString::from("/OUT:foo.lib"),
                    OsString::from("main.obj"),
                ],
                Path::new("."),
            )
            .unwrap();
            assert_eq!(
                archive.arguments,
                vec![
                    OsString::from(lib_flag),
                    OsString::from("/OUT:foo.lib"),
                    OsString::from("main.obj"),
                ]
            );
        }
    }

    #[test]
    fn linker_validates_and_strips_matching_leading_flavor() {
        let mut manifest = test_manifest_for_profile("windows-x86_64-msvc");
        manifest
            .injected_args
            .insert(ToolKind::Linker, vec!["/libpath:/sdk/um/x64".into()]);

        let linked = prepare_bound_linker_invocation(
            &manifest,
            &[
                OsString::from("-flavor"),
                OsString::from("link"),
                OsString::from("/NOLOGO"),
                OsString::from("main.obj"),
            ],
            Path::new("."),
        )
        .unwrap();
        assert_eq!(
            linked.arguments,
            vec![
                OsString::from("/libpath:/sdk/um/x64"),
                OsString::from("/NOLOGO"),
                OsString::from("main.obj"),
            ]
        );

        let archived = prepare_bound_linker_invocation(
            &manifest,
            &[
                OsString::from("-flavor"),
                OsString::from("link"),
                OsString::from("/lib"),
                OsString::from("/OUT:foo.lib"),
                OsString::from("main.obj"),
            ],
            Path::new("."),
        )
        .unwrap();
        assert_eq!(
            archived.arguments,
            vec![
                OsString::from("/lib"),
                OsString::from("/OUT:foo.lib"),
                OsString::from("main.obj"),
            ]
        );

        for invalid in [
            vec![OsString::from("-flavor"), OsString::from("gnu")],
            vec![OsString::from("-flavor")],
            vec![
                OsString::from("main.obj"),
                OsString::from("-flavor"),
                OsString::from("link"),
            ],
        ] {
            assert!(
                validate_and_sanitize_linker_binding(&manifest, &invalid)
                    .is_err(),
                "{invalid:?}"
            );
        }
    }
}
