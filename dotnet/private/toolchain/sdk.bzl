load("@bazel_tools//tools/build_defs/repo:utils.bzl", "update_attrs")
load("//dotnet/private:platforms.bzl", "generate_toolchain_names")
load("//dotnet/private/msbuild:nuget.bzl", "NUGET_BUILD_CONFIG", "prepare_nuget_config")
load("//dotnet/private/toolchain:common.bzl", "default_tfm", "detect_host_platform")
load("//dotnet/private/toolchain:sdk_urls.bzl", "DOTNET_SDK_URLS")
load("//deps:public_nuget.bzl", "PACKAGES")

SDK_NAME = "dotnet_sdk"

_download_sdk_attrs = {
    "version": attr.string(),
    "nuget_repo": attr.label(mandatory = True),
    "shas": attr.string_dict(),
}

def msbuild_register_toolchains(version = None, shas = {}, nuget_repo = "nuget"):
    if not version:
        fail('msbuild_register_toolchains: version must be a string like "3.1.100" or "host"')

    # if version == "host":
    #     _dotnet_host_sdk(name = SDK_NAME, nuget_repo = nuget_repo)
    # else:
    parsed = _parse_version(version)
    if parsed == None or parsed[0] < 6:
        fail("cannot use version %s; dotnet 6+ is required for rules_msbuild" % version)

    dotnet_download_sdk(
        name = SDK_NAME,
        version = version,
        shas = shas,
        nuget_repo = nuget_repo,
    )
    # _register_toolchains(SDK_NAME)

def _dotnet_host_sdk_impl(ctx):
    os, _ = detect_host_platform(ctx)
    dotnet_name = "dotnet" + (".exe" if os == "windows" else "")
    dotnet_path = ctx.which(dotnet_name)
    if dotnet_path == None:
        fail("could not find {} on path".format(dotnet_name))

    # Keep a CLI first run from editing the user's PATH.
    env = {"DOTNET_ADD_GLOBAL_TOOLS_TO_PATH": "false"}
    version = _try_execute(ctx, [dotnet_path, "--version"], env).strip()
    if version[0] != "6":
        fail("cannot use dotnet version %s; dotnet 6 is required for rules_msbuild. Download and install from https://dotnet.microsoft.com/download" % version)

    sdk_list = _try_execute(ctx, [dotnet_path, "--list-sdks"], env).split("\n")
    if len(sdk_list) == 0:
        fail("no dotnet sdks are installed")

    sdk_path = None
    for line in sdk_list:
        # example output: `5.0.202 [/usr/local/share/dotnet/sdk]`
        parts = line.split(" ", 1)
        sdk_version = parts[0]
        if sdk_version != version:
            continue
        sdk_path = ctx.path(parts[1][1:-1])
        break

    if sdk_path == None:
        fail("could not find {} in sdk list:\n{}".format(version, sdk_list))

    # sdk_path points to something like `/usr/local/share/dotnet/sdk` which contains a subfolders of all sdk versions
    # i.e. readdir of sdk_path will return: `2.0.3, 2.1.504, ... 5.0.2020`
    # the parent dir is the location of the dotnet exe and contains templates packs host and such
    dotnet_root = sdk_path.dirname
    repo_root = ctx.path("")
    for p in dotnet_root.readdir():
        if p.basename == "sdk":
            ctx.symlink(p.get_child(version).realpath, "sdk/" + version)
            continue
        ctx.symlink(p.realpath, p.basename)
    _sdk_build_file(ctx, version)

def _try_execute(ctx, args, environment = {}):
    res = ctx.execute(args, environment = environment)
    if res.return_code != 0:
        fail("error {} executing `{}`: {}".format(res.return_code, " ".join(args), res.stderr))
    return res.stdout

def _sdk_url(version, os, arch):
    platform_map = {
        ("windows", "amd64"): ("win-x64", "zip"),
        ("windows", "arm64"): ("win-arm64", "zip"),
        ("linux", "amd64"): ("linux-x64", "tar.gz"),
        ("linux", "arm64"): ("linux-arm64", "tar.gz"),
        ("darwin", "amd64"): ("osx-x64", "tar.gz"),
        ("darwin", "arm64"): ("osx-arm64", "tar.gz"),
    }
    key = (os, arch)
    if key not in platform_map:
        fail("unsupported platform: {}_{}".format(os, arch))
    plat, ext = platform_map[key]
    return "https://builds.dotnet.microsoft.com/dotnet/Sdk/{v}/dotnet-sdk-{v}-{p}.{e}".format(
        v = version,
        p = plat,
        e = ext,
    )

def _dotnet_download_sdk_impl(ctx):
    version = ctx.attr.version
    os, arch = detect_host_platform(ctx)

    platform = os + "_" + arch
    shas = getattr(ctx.attr, "shas", {})
    sdk_sha = ""
    if platform in shas:
        sdk_sha = shas[platform]

    # Look up URL from pre-configured table; fall back to constructing from version pattern
    url = None
    if version in DOTNET_SDK_URLS and platform in DOTNET_SDK_URLS[version]:
        entry = DOTNET_SDK_URLS[version][platform]
        url = entry[0]
        if sdk_sha == "" and len(entry) > 1 and entry[1] != "":
            sdk_sha = entry[1]
    if url == None:
        url = _sdk_url(version, os, arch)

    ctx.report_progress("Downloading Dotnet Sdk from {}".format(url))

    res = ctx.download_and_extract(url, sha256 = sdk_sha)

    attr_udpates = {}
    if sdk_sha == "":
        shas = getattr(ctx.attr, "shas", {})
        orig = dict(shas.items())
        orig[platform] = res.sha256
        attr_udpates["shas"] = orig

    _sdk_build_file(ctx, ctx.attr.version)

    return update_attrs(ctx.attr, _download_sdk_attrs, attr_udpates)

_dotnet_host_sdk = repository_rule(
    implementation = _dotnet_host_sdk_impl,
    attrs = {
        "nuget_repo": attr.string(mandatory = True),
    },
)

dotnet_download_sdk = repository_rule(
    implementation = _dotnet_download_sdk_impl,
    attrs = _download_sdk_attrs,
)

def _sdk_build_file(ctx, version):
    """Creates the BUILD file for the downloaded dotnet sdk

    Assumes there is only one SDK in this directory, this is accurate for an
    individual directory, but dotnet is structured to allow multiple sdk versions to
    exist nicely next to each other.
    """
    root = ctx.file("ROOT")

    ctx.template("AlternateCommonProps.props", Label("//dotnet/private/msbuild:AlternateCommonProps.props"), executable = False)
    ctx.template("Directory.Bazel.props", Label("//dotnet/private/msbuild:Directory.Bazel.props"), executable = False)

    dynamics = []

    # create dotnet init files so dotnet doesn't noisily print them out on the first build
    init_files = [
        ".dotnet/{}.{}".format(version, f)
        for f in [
            "aspNetCertificateSentinel",
            "dotnetFirstUseSentinel",
            "toolpath.sentinel",
        ]
    ]

    for f in init_files:
        ctx.file(f, "")

    os, arch = detect_host_platform(ctx)
    if os == "windows":
        # only on windows, on non-windows, there won't be an exe extension and it registers as a self edge
        # dependency loop
        dynamics.append("""filegroup(
   name = "dotnet",
   srcs = ["dotnet.exe"],
)""")

    nuget_repo = str(ctx.attr.nuget_repo).split("//")[0]
    deps_dict = {}
    for k in PACKAGES.keys():
        parts = k.split("/")
        deps_dict["{}//{}".format(nuget_repo, parts[0])] = True
    builder_deps = [k for k in deps_dict.keys()]

    builder_tfm = default_tfm(version)
    ctx.template(
        "BUILD.bazel",
        Label("@rules_msbuild//dotnet/private/toolchain:BUILD.sdk.bazel"),
        executable = False,
        substitutions = {
            "{dotnetos}": os,
            "{dotnetarch}": arch,
            "{exe}": ".exe" if os == "windows" else "",
            "{version}": version,
            "{major_version}": version.split(".")[0],
            # sdk deps
            "{dynamics}": "\n".join(dynamics),

            # dotnet_config
            # assumes this will be put in <output_base>/external/<sdk_name>
            "{trim_path}": str(ctx.path("").dirname.dirname),

            # the sdk has an execution time dependency on the primary nuget repo
            # all nuget repos have a loading time dependency on the dotnet binary that is downloaded with the sdk.
            # It's almost a circular dependency, but not quite.
            "{nuget_config}": "{}//:{}".format(nuget_repo, NUGET_BUILD_CONFIG),
            "{tfm_mapping}": "{}//:tfm_mapping".format(nuget_repo),
            "{nuget_repo}": nuget_repo,
            "{builder_deps}": "\",\n        \"".join(builder_deps),
            "{builder_tfm}": builder_tfm,
        },
    )

def _register_toolchains(repo):
    labels = [
        "@{}//:{}".format(repo, name)
        for name in generate_toolchain_names()
    ]
    native.register_toolchains(*labels)

def _parse_version(version):
    """Parses a version string like "3.1" and returns a tuple of numbers or None"""
    l, r = 0, 0
    parsed = []
    for c in version.elems():
        if c == ".":
            if l == r:
                # empty component
                return None
            parsed.append(int(version[l:r]))
            r += 1
            l = r
            continue

        if c.isdigit():
            r += 1
            continue

        # pre-release suffix
        break

    if l == r:
        # empty component
        return None
    parsed.append(int(version[l:r]))
    if len(parsed) == 2:
        # first minor version, like (1, 15)
        parsed.append(0)
    if len(parsed) != 3:
        # too many or too few components
        return None
    if r < len(version):
        # pre-release suffix
        parsed.append(version[r:])
    return tuple(parsed)
