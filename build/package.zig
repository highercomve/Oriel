//! Packaging step builder for Oriel applications.
//!
//! Provides pluggable package format dispatch per target OS.
//! Supported formats: .deb, .rpm, .AppImage on Linux, NSIS setup.exe on
//! Windows, .app bundle and .dmg on macOS.

const std = @import("std");
const metadata_mod = @import("../tools/package/metadata.zig");
const espeak_data = @import("espeak_data.zig");

pub const targetToDebArch = metadata_mod.targetToDebArch;
pub const targetToRpmArch = metadata_mod.targetToRpmArch;
pub const targetToAppImageArch = metadata_mod.targetToAppImageArch;
pub const targetToFlatpakArch = metadata_mod.targetToFlatpakArch;

/// Target package formats supported by Oriel.
///
/// Supported formats:
/// - `deb`: Debian package (.deb) generated via nfpm.
/// - `rpm`: Red Hat package (.rpm) generated via nfpm.
/// - `appimage`: AppImage bundle (.AppImage).
/// - `nsis`: Windows installer (`setup.exe`) generated via `makensis` (cross-builds from Linux).
/// - `app`: macOS application bundle (`<Name>.app`: Info.plist, icon.icns; ad-hoc signed on a Mac).
/// - `dmg`: macOS disk image with the .app and an Applications link (`hdiutil`, macOS hosts).
/// - `msix`: Windows MSIX package (tools/package/msix.zig; no SDK needed to
///   build it, signtool to sign it). Opt-in: see `PackageOptions.msix`.
/// - `flatpak`: Linux Flatpak bundle (`.flatpak`; tools/package/flatpak.zig:
///   no SDK or flatpak-builder needed, the `flatpak` command alone).
///   Opt-in: see `PackageOptions.flatpak`.
///
/// Future formats:
/// - `msi`: Windows installer MSI generated via WiX toolset.
pub const Format = enum {
    deb,
    rpm,
    appimage,
    nsis,
    app,
    dmg,
    msix,
    flatpak,
};

/// Return default package formats for a given operating system.
pub fn defaultFormats(os_tag: std.Target.Os.Tag) []const Format {
    return switch (os_tag) {
        .linux => &.{ .deb, .rpm, .appimage },
        .windows => &.{.nsis},
        .macos => &.{ .app, .dmg },
        else => &.{},
    };
}

/// App metadata defined once and shared by all package formats.
pub const Metadata = struct {
    id: []const u8,
    name: []const u8,
    exe_name: []const u8,
    version: []const u8,
    summary: []const u8,
    description: []const u8,
    publisher: []const u8,
    license: ?[]const u8,
    homepage: ?[]const u8,
    categories: []const u8,
    icon: std.Build.LazyPath,
    extra_deb_depends: []const []const u8,
    extra_rpm_depends: []const []const u8,
    url_schemes: []const []const u8,
    replaces: []const []const u8 = &.{},
    conflicts: []const []const u8 = &.{},
    winget: ?Winget = null,
};

/// Build-time options specified in an app's build.zig via `addApp(..., .{ .package = .{ ... } })`.
pub const PackageOptions = struct {
    /// Reverse-DNS application ID (e.g. "dev.oriel.ReactNotes").
    /// Must match the GTK application ID used at runtime.
    /// Defaults to "dev.oriel.<exe_name>".
    id: ?[]const u8 = null,

    /// Human-friendly display name (e.g. "React Notes").
    /// Defaults to the executable name.
    name: ?[]const u8 = null,

    /// Short one-line summary / comment for desktop entry and package managers.
    /// Defaults to "<name> application".
    summary: ?[]const u8 = null,

    /// Longer multi-line description for package managers (deb/rpm).
    /// Defaults to `summary`.
    description: ?[]const u8 = null,

    /// Publisher / maintainer / vendor name and contact (e.g. "Acme Corp <team@acme.com>").
    /// Used by deb Maintainer, rpm Vendor/Packager, and future NSIS/MSI publisher.
    /// Defaults to the display name.
    publisher: ?[]const u8 = null,

    /// SPDX license identifier (e.g. "MIT", "Apache-2.0").
    /// Optional; omitted from package metadata when null.
    license: ?[]const u8 = null,

    /// Project homepage URL.
    /// Optional; omitted from package metadata when null.
    homepage: ?[]const u8 = null,

    /// Semicolon-delimited desktop categories (e.g. "Utility;TextEditor;").
    /// Defaults to "Utility;".
    categories: ?[]const u8 = null,

    /// Version string (e.g. "0.1.0"). Defaults to "0.1.0".
    version: ?[]const u8 = null,

    /// Target package formats to build. Overrides defaultFormats(os) if specified.
    formats: ?[]const Format = null,

    /// Extra runtime dependencies for Debian packages.
    extra_deb_depends: []const []const u8 = &.{},

    /// Extra runtime dependencies for RPM packages.
    extra_rpm_depends: []const []const u8 = &.{},

    /// Linux packages (deb, rpm) this one takes over: installing it upgrades
    /// them (deb Replaces, rpm Obsoletes). E.g. the app's earlier package name.
    replaces: []const []const u8 = &.{},

    /// Linux packages (deb, rpm) that can't be installed alongside this one.
    conflicts: []const []const u8 = &.{},

    /// Optional path to WebView2Loader.dll for Windows packages.
    /// If null, can also be provided via `-Dwebview2-loader=<path>` build option.
    /// When provided, the DLL is copied next to the Windows executable in the installer.
    /// Available from the Microsoft.Web.WebView2 NuGet package (runtimes/win-x64/native/WebView2Loader.dll).
    webview2_loader: ?std.Build.LazyPath = null,

    /// What the packages contain besides the app's executable (all formats).
    contents: Contents = .{},

    /// Windows: WinGet manifests for the NSIS installer. `oriel package
    /// -Dwinget-url=<base URL the setup.exe is published under>` writes them
    /// to `zig-out/package/winget/` (the three files `wingetcreate submit`
    /// takes). Needs `license`.
    winget: ?Winget = null,

    /// Windows: the `.msix` format's settings (add `.msix` to `formats`).
    /// Signing is never set here: `-Dmsix-pfx=<file>` (password in
    /// $ORIEL_MSIX_PFX_PASSWORD) or `-Dmsix-cert-sha1=<thumbprint>` (a
    /// certificate in the user's store), or $ORIEL_MSIX_PFX /
    /// $ORIEL_MSIX_CERT_SHA1; `-Dmsix-timestamp=<url>` timestamps it.
    msix: Msix = .{},

    /// Linux: the `.flatpak` format's settings (add `.flatpak` to `formats`).
    /// The sandbox permissions come from the app's modules and declared
    /// permissions; these are the flatpak-specific knobs.
    flatpak: Flatpak = .{},
};

/// See `PackageOptions.msix` and tools/package/msix.zig.
pub const Msix = struct {
    /// Identity Publisher: the signing certificate's Subject, exactly
    /// ("CN=Contoso Ltd, O=Contoso Ltd, C=US"). Null: an unsigned package
    /// (publisher "CN=<package.publisher>" plus Windows 11's unsigned OID;
    /// `Add-AppxPackage -AllowUnsigned`, for development and testing).
    publisher: ?[]const u8 = null,
    /// PublisherDisplayName (default: `package.publisher`).
    publisher_display_name: ?[]const u8 = null,
    /// Identity Name (default: `package.id`): [A-Za-z0-9.-], 3-50 characters.
    identity_name: ?[]const u8 = null,
    /// The oldest Windows it installs on (TargetDeviceFamily MinVersion).
    min_version: []const u8 = "10.0.17763.0",
    /// A package to upload to the Microsoft Store: unsigned, with the
    /// Store's `publisher` and `identity_name` (the app's Product identity
    /// page in Partner Center). Partner Center signs it, so no certificate.
    store: bool = false,
};

/// See `PackageOptions.flatpak` and tools/package/flatpak.zig.
pub const Flatpak = struct {
    /// The org.gnome.Platform branch to run on ("48", "49", "50", "master").
    /// Override once the app needs a newer WebKitGTK than the default's.
    runtime_version: ?[]const u8 = null,
    /// The branch name for the bundle ref (default: "stable").
    branch: ?[]const u8 = null,
    /// Extra `flatpak build-finish` permissions (--finish-arg values, e.g.
    /// "--filesystem=xdg-documents"), for needs the modules don't cover.
    /// The ones the modules derive are added automatically and can't be
    /// overridden here.
    extra_finish_args: []const []const u8 = &.{},
};

/// See `PackageOptions.winget` and tools/package/winget.zig.
pub const Winget = struct {
    /// PackageIdentifier, `Publisher.App` (e.g. "Acme.MyApp").
    id: []const u8,
    /// The short name for `winget install <moniker>` (e.g. "myapp").
    moniker: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    license_url: ?[]const u8 = null,
    release_notes_url: ?[]const u8 = null,
};

/// The package's contents besides the app's executable
/// (`PackageOptions.contents`), for every format:
///
/// - deb/rpm: without extra executables or files the app is `/usr/bin/<exe>`
///   as always; with them, the app, the extra executables and the files go to
///   `/usr/lib/<exe>/` and `/usr/bin` gets symlinks to the executables (so a
///   program finds its companions next to its own, symlink-resolved, path).
/// - AppImage: `usr/bin/` next to the app.
/// - NSIS: `$INSTDIR` (the uninstaller removes them again).
/// - macOS: `<Name>.app/Contents/MacOS/` for executables and Mach-O files,
///   signed inside-out with the bundle; other files in `Contents/Resources/`
///   behind a `Contents/MacOS/<top-level name>` symlink.
///
/// ```zig
/// .contents = .{
///     .executables = &.{cli},
///     .files = &.{.{ .path = "data/model.bin", .source = b.path("model.bin") }},
/// },
/// ```
pub const Contents = struct {
    /// Other executables of the build (e.g. a CLI), installed next to the app's
    /// executable under their file names; on Linux also linked into /usr/bin.
    executables: []const *std.Build.Step.Compile = &.{},
    /// Files placed next to the app's executable: `path` is relative to the
    /// executable's directory (no absolute paths, no `..`), e.g. "data/model.bin".
    /// Installed as-is (not stripped), mode 0644 on Linux and macOS. In a
    /// macOS bundle, files that aren't Mach-O code go to Contents/Resources,
    /// reached from Contents/MacOS through a symlink of their top-level name.
    files: []const File = &.{},
    /// Oriel's runtime libraries and data the app was built with
    /// (libggml-cuda.so with -Dggml_cuda, libggml-vulkan.so with
    /// -Dggml_vulkan, libggml-cpu-x64v3.so on x86-64 Linux, espeak-ng-data/
    /// with -Dkokoro). Default on. A `files`
    /// entry of the same path replaces it.
    runtime_libraries: bool = true,
    /// Strip debug info and symbols from ELF executables/libraries in packages
    /// (Linux): the app, `executables` and the runtime libraries (the dynamic
    /// symbol table stays, so `-rdynamic` exports still reach plugins).
    /// `zig build`'s zig-out keeps them. Default on. This strips the app's own
    /// executable too, so a packaged ReleaseSafe app's crash traces show
    /// addresses, not function names: set `.strip = false` to ship symbols.
    strip: bool = true,
};

/// A file in `Contents.files`.
pub const File = struct {
    /// Destination relative to the app executable's directory, `/`-separated
    /// (e.g. "data/model.bin"): not absolute, no `.` or `..` components, none
    /// of `\ : * ? " < > | =`.
    path: []const u8,
    source: std.Build.LazyPath,
};

/// What every package format ships, resolved once from `Contents`
/// (stripped copies when asked to).
pub const Payload = struct {
    /// The app's executable.
    exe: std.Build.LazyPath,
    /// Other executables; each file's basename is its installed name.
    executables: []const std.Build.LazyPath = &.{},
    /// Files at a path relative to the app's executable.
    files: []const File = &.{},

    /// `--extra-exe <path>` and `--extra-file <relpath>=<path>` for the
    /// `package-*` commands (file arguments: the cache tracks their content).
    fn addArgs(p: Payload, b: *std.Build, run: *std.Build.Step.Run) void {
        for (p.executables) |e| {
            run.addArg("--extra-exe");
            run.addFileArg(e);
        }
        for (p.files) |f| {
            run.addArg("--extra-file");
            run.addPrefixedFileArg(b.fmt("{s}=", .{f.path}), f.source);
        }
    }
};

/// Resolve `contents` for `exe`: the extra executables, the files, Oriel's
/// runtime libraries, stripped when `contents.strip` and the target is ELF.
fn resolvePayload(
    b: *std.Build,
    oriel_dep: *std.Build.Dependency,
    package_tool: *std.Build.Step.Compile,
    exe: *std.Build.Step.Compile,
    contents: Contents,
) Payload {
    const elf = exe.root_module.resolved_target.?.result.ofmt == .elf;
    const strip = contents.strip and elf;
    var executables: std.ArrayList(std.Build.LazyPath) = .empty;
    var files: std.ArrayList(File) = .empty;
    for (contents.executables) |e| {
        const bin = noDevAgent(b, package_tool, e.getEmittedBin(), e.out_filename);
        executables.append(b.allocator, if (strip) strippedElf(b, package_tool, bin, e.out_filename) else bin) catch @panic("OOM");
    }
    files.appendSlice(b.allocator, contents.files) catch @panic("OOM");
    if (contents.runtime_libraries) {
        for (@import("../build.zig").gpu_backend_libraries) |lib_name| {
            const lib = oriel_dep.builder.named_lazy_paths.get(lib_name) orelse continue;
            const name = b.fmt("{s}.so", .{lib_name});
            // The app ships its own copy: keep that one.
            const own = for (contents.files) |f| {
                if (std.ascii.eqlIgnoreCase(f.path, name)) break true;
            } else false;
            if (own) continue;
            files.append(b.allocator, .{ .path = name, .source = if (strip) strippedElf(b, package_tool, lib, name) else lib }) catch @panic("OOM");
        }
        // -Dkokoro: espeak-ng's compiled data (build/espeak_data.zig), as
        // espeak-ng-data/ next to the executable (macOS: Contents/Resources).
        if (espeak_data.fromDependency(b, oriel_dep.builder)) |data| {
            for (data.files) |rel| {
                const path = b.fmt("{s}/{s}", .{ espeak_data.name, rel });
                const own = for (contents.files) |f| {
                    if (std.ascii.eqlIgnoreCase(f.path, path)) break true;
                } else false;
                if (!own) files.append(b.allocator, .{ .path = path, .source = espeak_data.filePath(oriel_dep.builder, rel) }) catch @panic("OOM");
            }
        }
    }
    const bin = noDevAgent(b, package_tool, exe.getEmittedBin(), exe.out_filename);
    return .{
        .exe = if (strip) strippedElf(b, package_tool, bin, exe.out_filename) else bin,
        .executables = executables.items,
        .files = files.items,
    };
}

/// `src`, copied only when it contains no dev agent (src/core/agent.zig,
/// which only development builds have): `package_tool check-no-agent`
/// fails the build otherwise. Every package takes its executables from
/// here, so none can ship the agent's control socket.
fn noDevAgent(b: *std.Build, package_tool: *std.Build.Step.Compile, src: std.Build.LazyPath, basename: []const u8) std.Build.LazyPath {
    const run = b.addRunArtifact(package_tool);
    run.setName(b.fmt("check {s} has no dev agent", .{basename}));
    run.addArgs(&.{ "check-no-agent", "--in" });
    run.addFileArg(src);
    run.addArg("--out");
    return run.addOutputFileArg(basename);
}

/// `src` without its symbol table and debug info (`package_tool strip-elf`),
/// named `basename`. (`zig objcopy` can't strip ELF files yet.)
fn strippedElf(b: *std.Build, package_tool: *std.Build.Step.Compile, src: std.Build.LazyPath, basename: []const u8) std.Build.LazyPath {
    const run = b.addRunArtifact(package_tool);
    run.setName(b.fmt("strip {s}", .{basename}));
    run.addArgs(&.{ "strip-elf", "--in" });
    run.addFileArg(src);
    run.addArg("--out");
    return run.addOutputFileArg(basename);
}

/// A step failing with why `contents` can't be packaged, or null.
/// See metadata.webview2LoaderProblem.
fn webview2LoaderProblem(os_tag: std.Target.Os.Tag, format: Format, has_loader: bool, native_ui: bool) ?[]const u8 {
    const windows_package = os_tag == .windows and (format == .nsis or format == .msix);
    return metadata_mod.webview2LoaderProblem(windows_package, has_loader, native_ui);
}

/// A boolean option given to the Oriel dependency (`.native_ui = true`).
fn dependencyFlag(oriel_dep: *std.Build.Dependency, name: []const u8) bool {
    const opt = oriel_dep.builder.user_input_options.get(name) orelse return false;
    return switch (opt.value) {
        .flag => true,
        .scalar => |s| std.mem.eql(u8, s, "true"),
        else => false,
    };
}

fn checkContents(b: *std.Build, contents: Contents) ?*std.Build.Step {
    for (contents.files) |f| {
        metadata_mod.validateRelativePath(f.path) catch {
            return &b.addFail(b.fmt("package contents: invalid file path \"{s}\": {s}", .{ f.path, @import("../tools/package/contents.zig").relative_path_rules })).step;
        };
    }
    for (contents.executables) |e| {
        if (e.kind != .exe) return &b.addFail(b.fmt("package contents: {s} is not an executable (use .files for libraries)", .{e.name})).step;
    }
    return null;
}

/// Format packaging context passed to each format builder function.
pub const Context = struct {
    b: *std.Build,
    oriel_dep: *std.Build.Dependency,
    package_tool: *std.Build.Step.Compile,
    metadata: Metadata,
    target: std.Build.ResolvedTarget,
    /// The app's executable and the package's other contents.
    payload: Payload,
    /// Fails the package steps when `PackageOptions.contents` is invalid.
    contents_error: ?*std.Build.Step = null,
    desktop_file: std.Build.LazyPath,
    icons_dir: std.Build.LazyPath,
    deb_deps: []const []const u8,
    rpm_deps: []const []const u8,
    appimage_runtime_override: ?[]const u8,
    webview2_loader: ?std.Build.LazyPath,
    /// macOS targets: the `.app` bundle of `exe` (a directory) and its name
    /// (for the package steps: signed for distribution when asked to).
    app_bundle: ?AppBundle,
    mac_signing: MacSigning = .{},
    /// `.share_target`: the Send To shortcut's name (null: no share target)
    /// and the "Open with" extensions (Windows installer).
    share_send_to: ?[]const u8 = null,
    share_extensions: []const []const u8 = &.{},
    /// `.share_target.types` (the MSIX Share Target's data formats).
    share_types: []const []const u8 = &.{},
    /// The declared permissions' kinds (MSIX capabilities).
    permission_kinds: []const []const u8 = &.{},
    /// `AppOptions.windows.capabilities` as `--capability` values
    /// (`<kind>:<name>`), for MSIX.
    msix_capabilities: []const []const u8 = &.{},
    msix: Msix = .{},
    /// `PackageOptions.flatpak`, for the `.flatpak` format.
    flatpak: Flatpak = .{},
};

fn shareTypes(options: anytype) []const []const u8 {
    if (!@hasField(@TypeOf(options), "share_target")) return &.{};
    const st = options.share_target orelse return &.{};
    return st.types;
}

/// `options.windows.capabilities` as `<kind>:<name>` (none when the
/// options have no `windows`).
fn msixCapabilities(b: *std.Build, options: anytype) []const []const u8 {
    if (!@hasField(@TypeOf(options), "windows")) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (options.windows.capabilities) |c| list.append(b.allocator, b.fmt("{s}:{s}", .{ @tagName(c.kind), c.name })) catch @panic("OOM");
    return list.items;
}

/// `options.macos` (empty when the options have none).
fn macosExtras(b: *std.Build, options: anytype) MacosExtras {
    if (!@hasField(@TypeOf(options), "macos")) return .{};
    var keys: std.ArrayList([]const u8) = .empty;
    for (options.macos.usage_descriptions) |u| keys.append(b.allocator, b.fmt("{s}={s}", .{ u.key, u.text })) catch @panic("OOM");
    return .{ .usage_keys = keys.items, .entitlements = options.macos.entitlements };
}

/// `AppOptions.macos`: what the bundle gets besides the permissions' keys.
const MacosExtras = struct {
    /// `--usage-key` values (`<key>=<text>`).
    usage_keys: []const []const u8 = &.{},
    entitlements: []const []const u8 = &.{},
};

/// The names of the permissions declared in `permissions` (a
/// `Permissions`: a field per kind, set when declared).
fn declaredKinds(b: *std.Build, permissions: anytype) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    inline for (@typeInfo(@TypeOf(permissions)).@"struct".fields) |f| {
        if (@field(permissions, f.name) != null) list.append(b.allocator, f.name) catch @panic("OOM");
    }
    return list.items;
}

/// The Send To name for `options.share_target`: its label, else the app's
/// name. Null without a share target.
fn shareSendTo(options: anytype, display_name: []const u8) ?[]const u8 {
    if (!@hasField(@TypeOf(options), "share_target")) return null;
    const st = options.share_target orelse return null;
    return st.label orelse display_name;
}

fn shareExtensions(options: anytype) []const []const u8 {
    if (!@hasField(@TypeOf(options), "share_target")) return &.{};
    const st = options.share_target orelse return &.{};
    return st.windows_extensions;
}

/// macOS distribution signing (see tools/package/sign_macos.zig).
pub const MacSigning = struct {
    identity: ?[]const u8 = null,
    notarize_profile: ?[]const u8 = null,
    dry_run: bool = false,

    fn active(self: MacSigning) bool {
        return self.identity != null or self.notarize_profile != null or self.dry_run;
    }
};

/// `-Dmacos-sign-identity`, `-Dmacos-notarize-profile` (or the
/// `ORIEL_MACOS_SIGN_IDENTITY` / `ORIEL_MACOS_NOTARIZE_PROFILE` environment
/// variables) and `-Dmacos-sign-dry-run`, declared once.
fn macSigningOptions(b: *std.Build) MacSigning {
    const env = &b.graph.environ_map;
    const nonEmpty = struct {
        fn f(v: ?[]const u8) ?[]const u8 {
            const s = v orelse return null;
            return if (s.len == 0) null else s;
        }
    }.f;
    return .{
        .identity = nonEmpty(getOrDeclareStringOption(b, "macos-sign-identity", "macOS packages: codesign identity (\"Developer ID Application: ...\", a SHA-1, or - for ad-hoc with the hardened runtime); default $ORIEL_MACOS_SIGN_IDENTITY") orelse env.get("ORIEL_MACOS_SIGN_IDENTITY")),
        .notarize_profile = nonEmpty(getOrDeclareStringOption(b, "macos-notarize-profile", "macOS packages: notarize the .dmg with this `xcrun notarytool store-credentials` profile; default $ORIEL_MACOS_NOTARIZE_PROFILE") orelse env.get("ORIEL_MACOS_NOTARIZE_PROFILE")),
        .dry_run = getOrDeclareBoolOption(b, "macos-sign-dry-run", "macOS packages: print the signing/notarization commands; sign ad-hoc with the hardened runtime") orelse false,
    };
}

fn getOrDeclareStringOption(b: *std.Build, comptime name: []const u8, comptime description: []const u8) ?[]const u8 {
    if (b.available_options_map.get(name) != null) {
        const option_ptr = b.user_input_options.getPtr(name) orelse return null;
        option_ptr.used = true;
        return switch (option_ptr.value) {
            .scalar => |s| s,
            else => null,
        };
    }
    return b.option([]const u8, name, description);
}

fn getOrDeclareBoolOption(b: *std.Build, comptime name: []const u8, comptime description: []const u8) ?bool {
    if (b.available_options_map.get(name) != null) {
        const option_ptr = b.user_input_options.getPtr(name) orelse return null;
        option_ptr.used = true;
        return switch (option_ptr.value) {
            .flag => true,
            .scalar => |s| !std.mem.eql(u8, s, "false"),
            else => null,
        };
    }
    return b.option(bool, name, description);
}

/// A copy of `bundle` signed for distribution (`package_tool sign-app`).
fn addSignedBundle(b: *std.Build, package_tool: *std.Build.Step.Compile, bundle: AppBundle, signing: MacSigning) AppBundle {
    const run = b.addRunArtifact(package_tool);
    run.addArg("sign-app");
    run.addArg("--app");
    run.addDirectoryArg(bundle.dir);
    run.addArg("--entitlements");
    run.addFileArg(bundle.entitlements);
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("signed");
    if (signing.identity) |id| run.addArgs(&.{ "--identity", id });
    if (signing.dry_run) run.addArg("--dry-run");
    // The keychain isn't an input the cache can see: sign on every package build.
    run.has_side_effects = true;
    const real_identity = signing.identity != null and !std.mem.eql(u8, signing.identity.?, "-");
    if (signing.notarize_profile != null and !real_identity and !signing.dry_run) {
        run.step.dependOn(&b.addFail("-Dmacos-notarize-profile needs -Dmacos-sign-identity=\"Developer ID Application: ...\" (notarization takes a Developer ID signature; add -Dmacos-sign-dry-run to see the commands)").step);
    }
    return .{ .dir = out_dir.path(b, bundle.name), .name = bundle.name, .entitlements = bundle.entitlements };
}

pub const AppBundle = struct {
    dir: std.Build.LazyPath,
    name: []const u8,
    /// `<Name>.entitlements` (hardened-runtime entitlements for the declared permissions).
    entitlements: std.Build.LazyPath,
};

/// Assemble the macOS `.app` bundle of `exe` with `package_tool package-app`.
fn addAppBundle(
    b: *std.Build,
    package_tool: *std.Build.Step.Compile,
    metadata: Metadata,
    target: std.Build.ResolvedTarget,
    exe: *std.Build.Step.Compile,
    payload: Payload,
    icons_dir: std.Build.LazyPath,
    permissions: anytype,
    document_types: []const []const u8,
    extras: MacosExtras,
    service: ?[]const u8,
) AppBundle {
    const min = target.result.os.version_range.semver.min;
    const run = b.addRunArtifact(package_tool);
    run.addArg("package-app");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("app");
    run.addArgs(&.{ "--app-id", metadata.id });
    run.addArgs(&.{ "--name", metadata.name });
    run.addArgs(&.{ "--exe-name", exe.name });
    run.addArgs(&.{ "--version", metadata.version });
    run.addArgs(&.{ "--min-os", b.fmt("{d}.{d}", .{ min.major, min.minor }) });
    for (metadata.url_schemes) |s| run.addArgs(&.{ "--url-scheme", s });
    for (document_types) |t| run.addArgs(&.{ "--document-type", t });
    if (service) |label| run.addArgs(&.{ "--service", label });
    // Usage texts for Info.plist (`--permission <kind>=<reason>`).
    inline for (@typeInfo(@TypeOf(permissions)).@"struct".fields) |f| {
        if (@field(permissions, f.name)) |reason| {
            const text = if (reason.len > 0) reason else b.fmt("{s} {s}", .{ metadata.name, @TypeOf(permissions).defaultReasonFor(f.name) });
            run.addArgs(&.{ "--permission", b.fmt("{s}={s}", .{ f.name, text }) });
        }
    }
    // `AppOptions.macos`: usage keys no kind writes, extra entitlements.
    for (extras.usage_keys) |u| run.addArgs(&.{ "--usage-key", u });
    for (extras.entitlements) |e| run.addArgs(&.{ "--entitlement", e });
    run.addArg("--bin");
    run.addFileArg(payload.exe);
    payload.addArgs(b, run);
    run.addArg("--icons-dir");
    run.addDirectoryArg(icons_dir);
    const name = b.fmt("{s}.app", .{metadata.name});
    return .{
        .dir = out_dir.path(b, name),
        .name = name,
        .entitlements = out_dir.path(b, b.fmt("{s}.entitlements", .{metadata.name})),
    };
}

pub fn addPackageSteps(
    b: *std.Build,
    oriel_dep: *std.Build.Dependency,
    options: anytype,
    exe: *std.Build.Step.Compile,
    dev_exe: ?*std.Build.Step.Compile,
    icons_dir: std.Build.LazyPath,
    app_icon: std.Build.LazyPath,
    permissions: anytype,
) void {
    const pkg_opts = options.package orelse PackageOptions{};
    const target = exe.root_module.resolved_target.?;
    const os_tag = target.result.os.tag;

    const exe_name = options.name;
    const display_name = pkg_opts.name orelse exe_name;
    const app_id = pkg_opts.id orelse b.fmt("dev.oriel.{s}", .{exe_name});
    const summary = pkg_opts.summary orelse b.fmt("{s} application", .{display_name});
    const description = pkg_opts.description orelse summary;
    const publisher = pkg_opts.publisher orelse metadata_mod.organizationFromAppId(app_id);
    const version = pkg_opts.version orelse "0.1.0";
    const categories = pkg_opts.categories orelse "Utility;";

    const metadata = Metadata{
        .id = app_id,
        .name = display_name,
        .exe_name = exe_name,
        .version = version,
        .summary = summary,
        .description = description,
        .publisher = publisher,
        .license = pkg_opts.license,
        .homepage = pkg_opts.homepage,
        .categories = categories,
        .icon = app_icon,
        .extra_deb_depends = pkg_opts.extra_deb_depends,
        .extra_rpm_depends = pkg_opts.extra_rpm_depends,
        .url_schemes = options.url_schemes,
        .replaces = pkg_opts.replaces,
        .conflicts = pkg_opts.conflicts,
        .winget = pkg_opts.winget,
    };

    // Derive dependencies from features
    var deb_deps: std.ArrayList([]const u8) = .empty;
    var rpm_deps: std.ArrayList([]const u8) = .empty;

    // Base GTK4 (+ WebKitGTK 6.0 for a WebView app) dependencies, with the oldest versions that
    // run: Oriel calls GTK 4.12 functions (gtk_css_provider_load_from_string),
    // and release builds need glibc 2.38. So Ubuntu 24.04 / Debian 13 /
    // Fedora 39 and later; on older ones (Ubuntu 22.04: GTK 4.6, glibc 2.35)
    // the package manager says why instead of installing an app that can't start.
    // A -Dnative_ui app draws its pages itself and links no WebKitGTK.
    const has_webview = !isFeatureEnabled(oriel_dep, "native_ui");
    deb_deps.append(b.allocator, "libgtk-4-1 (>= 4.12)") catch unreachable;
    if (has_webview) deb_deps.append(b.allocator, "libwebkitgtk-6.0-4") catch unreachable;
    deb_deps.append(b.allocator, "libc6 (>= 2.38)") catch unreachable;
    rpm_deps.append(b.allocator, "gtk4 >= 4.12") catch unreachable;
    if (has_webview) rpm_deps.append(b.allocator, "webkitgtk6.0") catch unreachable;
    rpm_deps.append(b.allocator, "glibc >= 2.38") catch unreachable;

    const has_global_shortcut = isFeatureEnabled(oriel_dep, "global_shortcut");
    const has_input = isFeatureEnabled(oriel_dep, "input");
    const has_clipboard = isFeatureEnabled(oriel_dep, "clipboard");

    if (has_global_shortcut or has_input) {
        deb_deps.append(b.allocator, "libx11-6") catch unreachable;
        rpm_deps.append(b.allocator, "libX11") catch unreachable;
    }
    if (has_input) {
        deb_deps.append(b.allocator, "libxkbcommon0") catch unreachable;
        deb_deps.append(b.allocator, "libxtst6") catch unreachable;
        rpm_deps.append(b.allocator, "libxkbcommon") catch unreachable;
        rpm_deps.append(b.allocator, "libXtst") catch unreachable;
    }
    if (has_input or has_clipboard) {
        deb_deps.append(b.allocator, "libwayland-client0") catch unreachable;
        rpm_deps.append(b.allocator, "libwayland-client") catch unreachable;
    }

    for (metadata.extra_deb_depends) |d| {
        deb_deps.append(b.allocator, d) catch unreachable;
    }
    for (metadata.extra_rpm_depends) |d| {
        rpm_deps.append(b.allocator, d) catch unreachable;
    }

    const package_tool = oriel_dep.artifact("package_tool");

    // Production desktop file in cache
    const run_desktop = b.addRunArtifact(package_tool);
    run_desktop.addArg("generate-desktop");
    run_desktop.addArg("--out");
    const desktop_file = run_desktop.addOutputFileArg(b.fmt("{s}.desktop", .{metadata.id}));
    run_desktop.addArgs(&.{
        "--id",               metadata.id,
        "--name",             metadata.name,
        "--exec",             metadata.exe_name,
        "--icon",             metadata.id,
        "--comment",          metadata.summary,
        "--categories",       metadata.categories,
        "--terminal",         "false",
        "--startup-notify",   "true",
        "--startup-wm-class", metadata.id,
    });
    for (metadata.url_schemes) |s| {
        run_desktop.addArgs(&.{ "--url-scheme", s });
    }

    const appimage_runtime_override = getOrDeclareAppImageRuntimeOption(b);

    var webview2_loader = pkg_opts.webview2_loader;
    if (webview2_loader == null) {
        if (getOrDeclareWebView2LoaderOption(b)) |wl| {
            webview2_loader = if (std.fs.path.isAbsolute(wl))
                .{ .cwd_relative = wl }
            else
                b.path(wl);
        }
    }

    if (os_tag == .windows and webview2_loader != null) {
        const install_loader = b.addInstallFileWithDir(webview2_loader.?, .bin, "WebView2Loader.dll");
        b.getInstallStep().dependOn(&install_loader.step);
        // `zig build dev` / `build-dev` install only the dev executable, not
        // the install step, so the loader must come along with it too.
        if (dev_exe) |d| d.step.dependOn(&install_loader.step);
    }

    // macOS: `zig build` also installs `zig-out/<Name>.app`: Launch Services
    // (deep links), notifications and permission prompts need a bundle.
    // The package contents, resolved once for every format.
    const payload = resolvePayload(b, oriel_dep, package_tool, exe, pkg_opts.contents);
    const contents_error = checkContents(b, pkg_opts.contents);

    var app_bundle: ?AppBundle = null;
    // Declared for every target (a CI script may pass them to all), used on macOS.
    const mac_signing_opts = macSigningOptions(b);
    const mac_signing: MacSigning = if (os_tag == .macos) mac_signing_opts else .{};
    if (os_tag == .macos) {
        const bundle = addAppBundle(b, package_tool, metadata, target, exe, payload, icons_dir, permissions, shareTypes(options), macosExtras(b, options), shareSendTo(options, display_name));
        b.getInstallStep().dependOn(installAppBundle(b, package_tool, bundle, bundle.name));
        app_bundle = bundle;
    }

    const ctx = Context{
        .b = b,
        .oriel_dep = oriel_dep,
        .package_tool = package_tool,
        .metadata = metadata,
        .target = target,
        .payload = payload,
        .contents_error = contents_error,
        .desktop_file = desktop_file,
        .icons_dir = icons_dir,
        .deb_deps = deb_deps.items,
        .rpm_deps = rpm_deps.items,
        .appimage_runtime_override = appimage_runtime_override,
        .webview2_loader = webview2_loader,
        .app_bundle = if (app_bundle) |bundle| (if (mac_signing.active()) addSignedBundle(b, package_tool, bundle, mac_signing) else bundle) else null,
        .mac_signing = mac_signing,
        .share_send_to = shareSendTo(options, display_name),
        .share_extensions = shareExtensions(options),
        .share_types = shareTypes(options),
        .permission_kinds = declaredKinds(b, permissions),
        .msix_capabilities = msixCapabilities(b, options),
        .msix = pkg_opts.msix,
        .flatpak = pkg_opts.flatpak,
    };

    // Determine target formats
    const target_formats = pkg_opts.formats orelse defaultFormats(os_tag);

    // Aggregate `package` step plus one `package-<format>` step per selected
    // format; each format's build graph is created once and shared by both.
    const package_step = getOrCreateStep(b, "package", "Build distribution packages");
    if (target_formats.len == 0) {
        const fail = b.addFail(b.fmt("no package formats for {s} yet", .{@tagName(os_tag)}));
        package_step.dependOn(&fail.step);
    }
    const native_ui = dependencyFlag(oriel_dep, "native_ui");
    for (target_formats) |fmt| {
        const step = addFormat(&ctx, fmt);
        if (contents_error) |fail| step.dependOn(fail);
        if (webview2LoaderProblem(os_tag, fmt, webview2_loader != null, native_ui)) |msg|
            step.dependOn(&b.addFail(msg).step);
        package_step.dependOn(step);
        getOrCreateStep(b, b.fmt("package-{s}", .{@tagName(fmt)}), b.fmt("Build only the {s} package", .{@tagName(fmt)})).dependOn(step);
    }
    // The bare executable, checked like every package's (no dev agent) and
    // stripped like them: what an in-app updater downloads. Its own step,
    // so `package` doesn't add a file nobody asked for; CI copies it from
    // zig-out/package, never from zig-out/bin.
    {
        const ext = if (os_tag == .windows) ".exe" else "";
        const filename = b.fmt("{s}-{s}-{s}-{s}{s}", .{ exe_name, version, @tagName(target.result.cpu.arch), @tagName(os_tag), ext });
        const install = b.addInstallFileWithDir(payload.exe, .prefix, b.fmt("package/{s}", .{filename}));
        if (contents_error) |fail| install.step.dependOn(fail);
        getOrCreateStep(b, "package-executable", "Install the checked, stripped executable into zig-out/package (updater payloads)").dependOn(&install.step);
    }
    if (os_tag == .linux and !containsFormat(target_formats, .flatpak)) {
        const step = addFormat(&ctx, .flatpak);
        if (contents_error) |fail| step.dependOn(fail);
        getOrCreateStep(b, "package-flatpak", "Build only the flatpak package").dependOn(step);
    }

    // Desktop entries for local runs (Linux): the GlobalShortcuts portal (and
    // the desktop's app list) only know apps with an installed .desktop file.
    // `desktop-entry`: the dev build (`<id>.Dev`, `oriel dev`) when there is
    // one, else the production build; `desktop-entry-release`: the production
    // build (`<id>`, `oriel build` / `oriel run`).
    const has_dev = dev_exe != null;
    addDesktopEntryStep(b, package_tool, metadata, icons_dir, payload.files, "desktop-entry", "Install the desktop entry and icons of the dev build (or the production build) into $XDG_DATA_HOME", if (has_dev) .{
        .id = b.fmt("{s}.Dev", .{metadata.id}),
        .name = b.fmt("{s} (Dev)", .{metadata.name}),
        .bin_name = b.fmt("{s}-dev", .{metadata.exe_name}),
        .compile = dev_exe.?,
    } else .{ .id = metadata.id, .name = metadata.name, .bin_name = metadata.exe_name, .compile = exe });
    addDesktopEntryStep(b, package_tool, metadata, icons_dir, payload.files, "desktop-entry-release", "Install the desktop entry and icons of the production build into $XDG_DATA_HOME", .{
        .id = metadata.id,
        .name = metadata.name,
        .bin_name = metadata.exe_name,
        .compile = exe,
    });
}

const DesktopTarget = struct {
    id: []const u8,
    name: []const u8,
    bin_name: []const u8,
    compile: *std.Build.Step.Compile,
};

fn addDesktopEntryStep(
    b: *std.Build,
    package_tool: *std.Build.Step.Compile,
    metadata: Metadata,
    icons_dir: std.Build.LazyPath,
    files: []const File,
    step_name: []const u8,
    description: []const u8,
    t: DesktopTarget,
) void {
    const run_dev_desktop = b.addRunArtifact(package_tool);
    run_dev_desktop.addArg("generate-desktop");
    run_dev_desktop.addArg("--out");
    const dev_desktop_file = run_dev_desktop.addOutputFileArg(b.fmt("{s}.desktop", .{t.id}));
    const abs_bin = b.pathFromRoot(b.getInstallPath(.bin, t.bin_name));
    run_dev_desktop.addArgs(&.{
        "--id",               t.id,
        "--name",             t.name,
        "--exec",             abs_bin,
        "--icon",             t.id,
        "--comment",          metadata.summary,
        "--categories",       metadata.categories,
        "--terminal",         "false",
        "--startup-notify",   "true",
        "--startup-wm-class", t.id,
    });
    for (metadata.url_schemes) |s| {
        run_dev_desktop.addArgs(&.{ "--url-scheme", s });
    }

    const run_install_desktop = b.addRunArtifact(package_tool);
    run_install_desktop.addArg("install-desktop-entry");
    run_install_desktop.addArg("--desktop");
    run_install_desktop.addFileArg(dev_desktop_file);
    run_install_desktop.addArg("--icons-dir");
    run_install_desktop.addDirectoryArg(icons_dir);
    run_install_desktop.addArg("--app-id");
    run_install_desktop.addArg(t.id);
    run_install_desktop.has_side_effects = true;

    const step = getOrCreateStep(b, step_name, description);
    step.dependOn(&b.addInstallArtifact(t.compile, .{}).step);
    // What the packages put next to the executable (libggml-cuda.so,
    // libggml-vulkan.so, `contents.files`): the installed app loads them
    // from its own directory, so a desktop entry install has them too.
    for (files) |f| step.dependOn(&b.addInstallFileWithDir(f.source, .bin, f.path).step);
    step.dependOn(&run_install_desktop.step);
}

fn containsFormat(formats: []const Format, format: Format) bool {
    for (formats) |f| if (f == format) return true;
    return false;
}

/// Dispatch format builder based on Format enum.
fn addFormat(ctx: *const Context, format: Format) *std.Build.Step {
    return switch (format) {
        .deb => addDeb(ctx),
        .rpm => addRpm(ctx),
        .appimage => addAppImage(ctx),
        .nsis => addNsis(ctx),
        .app => addApp(ctx),
        .dmg => addDmg(ctx),
        .msix => addMsix(ctx),
        .flatpak => addFlatpak(ctx),
    };
}

/// Windows .msix (see `PackageOptions.msix`).
fn addMsix(ctx: *const Context) *std.Build.Step {
    const b = ctx.b;
    const filename = b.fmt("{s}-{s}.msix", .{ ctx.metadata.exe_name, ctx.metadata.version });
    const run = b.addRunArtifact(ctx.package_tool);
    run.addArg("package-msix");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("msix");
    run.addArgs(&.{ "--filename", filename });
    run.addArgs(&.{ "--name", ctx.metadata.name });
    run.addArgs(&.{ "--exe-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--publisher", ctx.msix.publisher_display_name orelse ctx.metadata.publisher });
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    run.addArgs(&.{ "--description", ctx.metadata.summary });
    run.addArgs(&.{ "--arch", switch (ctx.target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86 => "x86",
        else => "x64",
    } });
    run.addArgs(&.{ "--min-version", ctx.msix.min_version });
    if (ctx.msix.publisher) |p| run.addArgs(&.{ "--msix-publisher", p });
    if (ctx.msix.identity_name) |n| run.addArgs(&.{ "--identity-name", n });
    if (ctx.msix.store) run.addArgs(&.{ "--msix-store", "true" });
    for (ctx.permission_kinds) |k| run.addArgs(&.{ "--permission", k });
    for (ctx.msix_capabilities) |c| run.addArgs(&.{ "--capability", c });
    if (ctx.share_send_to) |label| {
        run.addArgs(&.{ "--share-label", label });
        for (ctx.share_types) |t| run.addArgs(&.{ "--share-type", t });
        for (ctx.share_extensions) |e| run.addArgs(&.{ "--share-ext", e });
    }
    const env = &b.graph.environ_map;
    const pfx = getOrDeclareStringOption(b, "msix-pfx", "MSIX: sign with this .pfx (password in $ORIEL_MSIX_PFX_PASSWORD)") orelse env.get("ORIEL_MSIX_PFX");
    const sha1 = getOrDeclareStringOption(b, "msix-cert-sha1", "MSIX: sign with this certificate (thumbprint) from the user's store") orelse env.get("ORIEL_MSIX_CERT_SHA1");
    const ts = getOrDeclareStringOption(b, "msix-timestamp", "MSIX: RFC 3161 timestamp server URL");
    if (pfx) |p| run.addArgs(&.{ "--pfx", p });
    if (sha1) |s| run.addArgs(&.{ "--cert-sha1", s });
    if (ts) |t| run.addArgs(&.{ "--timestamp", t });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(b, run);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    if (ctx.webview2_loader) |loader| {
        run.addArg("--webview2-loader");
        run.addFileArg(loader);
    }
    const install = b.addInstallFileWithDir(out_dir.path(b, filename), .prefix, b.fmt("package/{s}", .{filename}));
    return &install.step;
}

/// Build Debian (.deb) package.
fn addDeb(ctx: *const Context) *std.Build.Step {
    const deb_arch = targetToDebArch(ctx.target.result.cpu.arch);
    const deb_filename = ctx.b.fmt("{s}_{s}_{s}.deb", .{ ctx.metadata.exe_name, ctx.metadata.version, deb_arch });

    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArg("package-deb");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("deb");
    run.addArgs(&.{ "--filename", deb_filename });
    run.addArgs(&.{ "--name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--arch", deb_arch });
    run.addArgs(&.{ "--maintainer", ctx.metadata.publisher });
    run.addArgs(&.{ "--description", ctx.metadata.description });
    if (ctx.metadata.homepage) |hp| {
        run.addArgs(&.{ "--homepage", hp });
    }
    if (ctx.metadata.license) |lic| {
        run.addArgs(&.{ "--license", lic });
    }
    run.addArgs(&.{ "--binary-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(ctx.b, run);
    run.addArg("--desktop");
    run.addFileArg(ctx.desktop_file);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    for (ctx.deb_deps) |dep| {
        run.addArgs(&.{ "--deb-dep", dep });
    }
    for (ctx.metadata.replaces) |r| run.addArgs(&.{ "--replaces", r });
    for (ctx.metadata.conflicts) |c| run.addArgs(&.{ "--conflicts", c });

    const install = ctx.b.addInstallFileWithDir(
        out_dir.path(ctx.b, deb_filename),
        .prefix,
        ctx.b.fmt("package/{s}", .{deb_filename}),
    );
    return &install.step;
}

/// Build RPM (.rpm) package.
fn addRpm(ctx: *const Context) *std.Build.Step {
    const rpm_arch = targetToRpmArch(ctx.target.result.cpu.arch);
    const rpm_filename = ctx.b.fmt("{s}-{s}-1.{s}.rpm", .{ ctx.metadata.exe_name, ctx.metadata.version, rpm_arch });

    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArg("package-rpm");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("rpm");
    run.addArgs(&.{ "--filename", rpm_filename });
    run.addArgs(&.{ "--name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--arch", rpm_arch });
    run.addArgs(&.{ "--maintainer", ctx.metadata.publisher });
    run.addArgs(&.{ "--description", ctx.metadata.description });
    if (ctx.metadata.homepage) |hp| {
        run.addArgs(&.{ "--homepage", hp });
    }
    if (ctx.metadata.license) |lic| {
        run.addArgs(&.{ "--license", lic });
    }
    run.addArgs(&.{ "--binary-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(ctx.b, run);
    run.addArg("--desktop");
    run.addFileArg(ctx.desktop_file);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    for (ctx.rpm_deps) |dep| {
        run.addArgs(&.{ "--rpm-dep", dep });
    }
    for (ctx.metadata.replaces) |r| run.addArgs(&.{ "--replaces", r });
    for (ctx.metadata.conflicts) |c| run.addArgs(&.{ "--conflicts", c });

    const install = ctx.b.addInstallFileWithDir(
        out_dir.path(ctx.b, rpm_filename),
        .prefix,
        ctx.b.fmt("package/{s}", .{rpm_filename}),
    );
    return &install.step;
}

/// Build AppImage package.
fn addAppImage(ctx: *const Context) *std.Build.Step {
    const appimage_arch = targetToAppImageArch(ctx.target.result.cpu.arch);
    const appimage_filename = ctx.b.fmt("{s}-{s}-{s}.AppImage", .{ ctx.metadata.exe_name, ctx.metadata.version, appimage_arch });

    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArg("package-appimage");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("appimage");
    run.addArgs(&.{ "--filename", appimage_filename });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(ctx.b, run);
    run.addArg("--desktop");
    run.addFileArg(ctx.desktop_file);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    run.addArgs(&.{ "--exe-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--arch", appimage_arch });
    run.addArg("--cache-dir");
    run.addArg(ctx.b.cache_root.path orelse ".zig-cache");
    if (ctx.appimage_runtime_override) |ro| {
        const lazy_ro: std.Build.LazyPath = if (std.fs.path.isAbsolute(ro))
            .{ .cwd_relative = ro }
        else
            ctx.b.path(ro);
        run.addArg("--runtime-override");
        run.addFileArg(lazy_ro);
    }

    const install = ctx.b.addInstallFileWithDir(
        out_dir.path(ctx.b, appimage_filename),
        .prefix,
        ctx.b.fmt("package/{s}", .{appimage_filename}),
    );
    return &install.step;
}

/// Build a Flatpak bundle (`<name>-<version>-<arch>.flatpak`).
///
/// The `flatpak` command does the archive (build-finish, build-export,
/// build-bundle); the sandbox permissions come from the app's modules and
/// declared permissions, plus `PackageOptions.flatpak.extra_finish_args`.
fn addFlatpak(ctx: *const Context) *std.Build.Step {
    const b = ctx.b;
    const flatpak_arch = targetToFlatpakArch(ctx.target.result.cpu.arch) orelse
        return &b.addFail(b.fmt("PackageFormats: the GNOME runtimes ship x86_64 and aarch64 only, not {s}: package {s} as deb, rpm or AppImage instead", .{ @tagName(ctx.target.result.cpu.arch), ctx.metadata.exe_name })).step;
    const filename = b.fmt("{s}-{s}-{s}.flatpak", .{ ctx.metadata.exe_name, ctx.metadata.version, flatpak_arch });

    const runtime_version = ctx.flatpak.runtime_version orelse
        getOrDeclareStringOption(b, "flatpak-runtime-version", "The org.gnome.Platform branch the .flatpak runs on (e.g. 50; default 49)") orelse "49";

    const run = b.addRunArtifact(ctx.package_tool);
    run.addArg("package-flatpak");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("flatpak");
    run.addArgs(&.{ "--filename", filename });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(ctx.b, run);
    run.addArg("--desktop");
    run.addFileArg(ctx.desktop_file);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    run.addArgs(&.{ "--exe-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--arch", flatpak_arch });
    run.addArgs(&.{ "--runtime-version", runtime_version });
    if (ctx.flatpak.branch) |br| run.addArgs(&.{ "--branch", br });
    run.addArgs(&.{ "--name", ctx.metadata.name });
    run.addArgs(&.{ "--summary", ctx.metadata.summary });
    run.addArgs(&.{ "--description", ctx.metadata.description });
    run.addArgs(&.{ "--publisher", ctx.metadata.publisher });
    if (ctx.metadata.license) |lic| run.addArgs(&.{ "--license", lic });
    if (ctx.metadata.homepage) |hp| run.addArgs(&.{ "--homepage", hp });

    // What the app's modules and declared permissions need from the sandbox
    // (hands: what's outside it). File dialogs, notifications and global
    // shortcuts go through portals and need none.
    const needs = featuresNeeds(ctx);
    var extras: std.ArrayList([]const u8) = .empty;
    if (needs.network) extras.append(b.allocator, "--share=network") catch @panic("OOM");
    if (needs.tray) extras.append(b.allocator, "--talk-name=org.kde.StatusNotifierWatcher") catch @panic("OOM");
    if (needs.audio) extras.append(b.allocator, "--socket=pulseaudio") catch @panic("OOM");
    if (needs.bluetooth) extras.append(b.allocator, "--system-talk-name=org.bluez") catch @panic("OOM");
    for (ctx.flatpak.extra_finish_args) |a| extras.append(b.allocator, a) catch @panic("OOM");
    for (extras.items) |a| run.addArgs(&.{ "--finish-arg", a });

    const install = b.addInstallFileWithDir(
        out_dir.path(ctx.b, filename),
        .prefix,
        b.fmt("package/{s}", .{filename}),
    );
    return &install.step;
}

/// What the modules and declared permissions need from a Flatpak sandbox
/// (a hole in it), for the `.flatpak` format's `--finish-arg`s.
fn featuresNeeds(ctx: *const Context) FlatpakNeeds {
    var needs: FlatpakNeeds = .{};
    needs.network = isFeatureEnabled(ctx.oriel_dep, "network") or
        isFeatureEnabled(ctx.oriel_dep, "share") or
        isFeatureEnabled(ctx.oriel_dep, "media_server") or
        isFeatureEnabled(ctx.oriel_dep, "updater") or
        hasKind(ctx.permission_kinds, "local_network");
    needs.tray = isFeatureEnabled(ctx.oriel_dep, "tray");
    // Recording (audio_capture) and playing (kokoro, GStreamer's video) go
    // through the sound server.
    needs.audio = isFeatureEnabled(ctx.oriel_dep, "audio_capture") or
        isFeatureEnabled(ctx.oriel_dep, "kokoro") or
        isFeatureEnabled(ctx.oriel_dep, "video") or
        hasKind(ctx.permission_kinds, "microphone") or
        hasKind(ctx.permission_kinds, "system_audio");
    needs.bluetooth = isFeatureEnabled(ctx.oriel_dep, "bluetooth");
    return needs;
}

/// The sandbox holes `featuresNeeds` derives (tools/package/flatpak.zig
/// turns them into `--finish-arg`s).
const FlatpakNeeds = struct {
    network: bool = false,
    tray: bool = false,
    audio: bool = false,
    bluetooth: bool = false,
};

/// A declared permission kind by name (`Context.permission_kinds`).
fn hasKind(kinds: []const []const u8, kind: []const u8) bool {
    for (kinds) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

/// Build Windows NSIS installer (`<name>-<version>-setup.exe`).
fn addNsis(ctx: *const Context) *std.Build.Step {
    const setup_filename = ctx.b.fmt("{s}-{s}-setup.exe", .{ ctx.metadata.exe_name, ctx.metadata.version });

    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArg("package-nsis");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("nsis");
    run.addArgs(&.{ "--filename", setup_filename });
    run.addArgs(&.{ "--name", ctx.metadata.name });
    run.addArgs(&.{ "--exe-name", ctx.metadata.exe_name });
    run.addArgs(&.{ "--version", ctx.metadata.version });
    run.addArgs(&.{ "--publisher", ctx.metadata.publisher });
    run.addArgs(&.{ "--app-id", ctx.metadata.id });
    if (ctx.metadata.homepage) |hp| {
        run.addArgs(&.{ "--homepage", hp });
    }
    for (ctx.metadata.url_schemes) |s| {
        run.addArgs(&.{ "--url-scheme", s });
    }
    if (ctx.share_send_to) |label| run.addArgs(&.{ "--send-to", label });
    for (ctx.share_extensions) |e| run.addArgs(&.{ "--open-with-ext", e });
    run.addArg("--bin");
    run.addFileArg(ctx.payload.exe);
    ctx.payload.addArgs(ctx.b, run);
    run.addArg("--icons-dir");
    run.addDirectoryArg(ctx.icons_dir);
    if (ctx.webview2_loader) |loader| {
        run.addArg("--webview2-loader");
        run.addFileArg(loader);
    }

    const install = ctx.b.addInstallFileWithDir(
        out_dir.path(ctx.b, setup_filename),
        .prefix,
        ctx.b.fmt("package/{s}", .{setup_filename}),
    );
    if (addWinget(ctx, out_dir.path(ctx.b, setup_filename), setup_filename)) |winget_step| {
        install.step.dependOn(winget_step);
    }
    return &install.step;
}

/// WinGet manifests for the setup.exe, when the app has `.winget` and
/// `-Dwinget-url` (or $ORIEL_WINGET_URL) names where it is published.
fn addWinget(ctx: *const Context, setup: std.Build.LazyPath, setup_filename: []const u8) ?*std.Build.Step {
    const w = ctx.metadata.winget orelse return null;
    const base = getOrDeclareStringOption(ctx.b, "winget-url", "Windows packages: base URL the setup.exe is published under (e.g. https://github.com/<o>/<r>/releases/download/v1.0.0); writes WinGet manifests to zig-out/package/winget; default $ORIEL_WINGET_URL") orelse
        ctx.b.graph.environ_map.get("ORIEL_WINGET_URL") orelse return null;
    if (base.len == 0) return null;
    const license = ctx.metadata.license orelse
        return &ctx.b.addFail("WinGet needs a license: set .package.license (e.g. \"MIT\")").step;
    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArgs(&.{ "package-winget", "--installer" });
    run.addFileArg(setup);
    run.addArgs(&.{ "--url", ctx.b.fmt("{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), setup_filename }) });
    run.addArgs(&.{ "--id", w.id, "--version", ctx.metadata.version, "--name", ctx.metadata.name });
    run.addArgs(&.{ "--publisher", ctx.metadata.publisher, "--license", license });
    run.addArgs(&.{ "--summary", ctx.metadata.summary, "--description", ctx.metadata.description });
    run.addArgs(&.{ "--app-id", ctx.metadata.id, "--arch", wingetArch(ctx.target.result.cpu.arch) });
    if (ctx.metadata.homepage) |h| run.addArgs(&.{ "--homepage", h });
    if (w.moniker) |m| run.addArgs(&.{ "--moniker", m });
    if (w.license_url) |u| run.addArgs(&.{ "--license-url", u });
    if (w.release_notes_url) |u| run.addArgs(&.{ "--release-notes-url", u });
    for (w.tags) |t| run.addArgs(&.{ "--tag", t });
    for (ctx.metadata.url_schemes) |s| run.addArgs(&.{ "--url-scheme", s });
    run.addArg("--out-dir");
    const dir = run.addOutputDirectoryArg("winget");
    const install = ctx.b.addInstallDirectory(.{ .source_dir = dir, .install_dir = .prefix, .install_subdir = "package/winget" });
    return &install.step;
}

fn wingetArch(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "arm64",
        .x86 => "x86",
        else => "x64",
    };
}

/// `zig-out/package/<Name>.app`.
fn addApp(ctx: *const Context) *std.Build.Step {
    const bundle = ctx.app_bundle orelse return &ctx.b.addFail(".app bundles are built for macOS targets only").step;
    return installAppBundle(ctx.b, ctx.package_tool, bundle, ctx.b.fmt("package/{s}", .{bundle.name}));
}

/// Install `bundle` at `<prefix>/<sub_path>`, replacing what was there (an
/// install directory step would keep stale files, breaking the signature).
fn installAppBundle(b: *std.Build, package_tool: *std.Build.Step.Compile, bundle: AppBundle, sub_path: []const u8) *std.Build.Step {
    const run = b.addRunArtifact(package_tool);
    run.addArg("install-app");
    run.addArg("--from");
    run.addDirectoryArg(bundle.dir);
    run.addArgs(&.{ "--to", b.getInstallPath(.prefix, sub_path) });
    run.has_side_effects = true;
    // The entitlements go next to the bundle: `<Name>.app` -> `<Name>.entitlements`.
    const ent_sub = b.fmt("{s}.entitlements", .{sub_path[0 .. sub_path.len - ".app".len]});
    run.step.dependOn(&b.addInstallFileWithDir(bundle.entitlements, .prefix, ent_sub).step);
    return &run.step;
}

/// `zig-out/package/<exe>-<version>.dmg`.
fn addDmg(ctx: *const Context) *std.Build.Step {
    const bundle = ctx.app_bundle orelse return &ctx.b.addFail(".dmg images are built for macOS targets only").step;
    const dmg_filename = ctx.b.fmt("{s}-{s}.dmg", .{ ctx.metadata.exe_name, ctx.metadata.version });
    const run = ctx.b.addRunArtifact(ctx.package_tool);
    run.addArg("package-dmg");
    run.addArg("--out-dir");
    const out_dir = run.addOutputDirectoryArg("dmg");
    run.addArgs(&.{ "--filename", dmg_filename });
    run.addArgs(&.{ "--volname", ctx.metadata.name });
    run.addArg("--app");
    run.addDirectoryArg(bundle.dir);
    const signing = ctx.mac_signing;
    if (signing.identity) |id| run.addArgs(&.{ "--identity", id });
    if (signing.notarize_profile) |p| run.addArgs(&.{ "--notarize-profile", p });
    if (signing.dry_run) run.addArg("--dry-run");
    if (signing.active()) run.has_side_effects = true;
    const install = ctx.b.addInstallFileWithDir(
        out_dir.path(ctx.b, dmg_filename),
        .prefix,
        ctx.b.fmt("package/{s}", .{dmg_filename}),
    );
    return &install.step;
}

/// Like `isFeatureEnabled`, for features whose default is not "on".
pub fn isFeatureEnabledDefault(dep: *std.Build.Dependency, comptime name: []const u8, default: bool) bool {
    if (dep.builder.user_input_options.get(name) == null) return default;
    return isFeatureEnabled(dep, name);
}

fn isFeatureEnabled(dep: *std.Build.Dependency, comptime name: []const u8) bool {
    if (dep.builder.user_input_options.get(name)) |opt| {
        switch (opt.value) {
            .flag => return true,
            .scalar => |s| return !std.mem.eql(u8, s, "false"),
            else => return true,
        }
    }
    return true; // default enabled
}

/// Return the top-level step `name`, creating it on first use, so the
/// build helpers can run more than once per `b` without `b.step` panicking.
pub fn getOrCreateStep(b: *std.Build, name: []const u8, description: []const u8) *std.Build.Step {
    if (b.top_level_steps.get(name)) |tls| {
        return &tls.step;
    }
    return b.step(name, description);
}

/// `-Dappimage-runtime`, declared once: `b.option` panics on a second
/// declaration, so later calls read the already-declared value.
fn getOrDeclareAppImageRuntimeOption(b: *std.Build) ?[]const u8 {
    if (b.available_options_map.get("appimage-runtime") != null) {
        const option_ptr = b.user_input_options.getPtr("appimage-runtime") orelse return null;
        option_ptr.used = true;
        return switch (option_ptr.value) {
            .scalar => |s| s,
            else => null,
        };
    }
    return b.option([]const u8, "appimage-runtime", "Override path to AppImage type-2 runtime");
}

/// `-Dwebview2-loader`, declared once: `b.option` panics on a second
/// declaration, so later calls read the already-declared value.
fn getOrDeclareWebView2LoaderOption(b: *std.Build) ?[]const u8 {
    if (b.available_options_map.get("webview2-loader") != null) {
        const option_ptr = b.user_input_options.getPtr("webview2-loader") orelse return null;
        option_ptr.used = true;
        return switch (option_ptr.value) {
            .scalar => |s| s,
            else => null,
        };
    }
    return b.option([]const u8, "webview2-loader", "Path to WebView2Loader.dll for Windows packaging");
}
