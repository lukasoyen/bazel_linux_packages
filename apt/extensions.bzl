"""
# Extension for downloading and extracting Debian/Ubuntu packages.

## Usage
Place the following in your `MODULE.bazel`. Then:
- run `bazel run @busybox//:lock` to create a lockfile and
- run `bazel run @busybox//:bin/busybox` to download/extract the package and run the binary.

```py
apt = use_extension("@bazel_linux_packages//apt:extensions.bzl", "apt")
apt.ubuntu(
    name = "busybox",
    lockfile = "//:focal.lock.json",
    packages = ["busybox"],
    suites = ["focal"],
)
use_repo(apt, "busybox")
```
"""

load("//apt/private:deb_download.bzl", "deb_download")
load("//apt/private:deb_install.bzl", "deb_install")
load("//apt/private:deb_repository.bzl", "deb_repository")
load("//apt/private:integrities.bzl", "INTEGRITIES")

def _input_data(cfg):
    return {"architectures": cfg.architectures, "packages": cfg.packages}

def _fact_lock(ctx, cfg, sources, source_names, facts):
    if cfg.lockfile:
        return ""
    if not hasattr(ctx, "facts"):
        fail("APT configuration '{}' requires a lockfile because this Bazel version does not support module extension facts.".format(cfg.name))

    inputs = []
    for name in source_names:
        if name not in sources:
            if not name.startswith("@"):
                fail("Unknown APT source {} in {}".format(name, cfg.name))
            sources[name] = deb_repository.external_source(ctx, name)
        inputs.append(sources[name])
    input_data = dict(_input_data(cfg), sources = [source.data for source in inputs])

    # Keep order: the resolver breaks ties using the first matching source.
    # Bump the version if the resolver or the stored lock format changes.
    key = json.encode([
        "apt-resolution-v1",
        input_data,
        cfg.resolve_transitive,
        [source.fingerprint for source in inputs],
    ])
    lock = facts.get(key) or ctx.facts.get(key)
    if lock == None:
        repositories = [source.read(ctx) for source in inputs]
        lock = deb_download.resolve(ctx, input_data, repositories, cfg.resolve_transitive).as_dict()
    facts[key] = lock
    return json.encode_indent(lock)

# Whenever these URLs are updated, please also update the `index_integrities()` in
# `MODULE.bazel` and run `bazel run //:update_index_integrities`.
DEFAULT_UBUNTU_URL = "https://snapshot.ubuntu.com/ubuntu/20250219T154000Z"
DEFAULT_DEBIAN_URL = "https://snapshot.debian.org/archive/debian/20250201T023325Z"

def _apt_extension(module_ctx):
    root_direct_deps = []
    root_direct_dev_deps = []

    facts = {}
    sources_by_name = {}
    integrity = dict(INTEGRITIES)

    for mod in module_ctx.modules:
        for cfg in mod.tags.index_integrity:
            integrity.update(cfg.integrities)

        for tag in ("source", "ubuntu", "debian"):
            for cfg in getattr(mod.tags, tag):
                name = cfg.name if tag == "source" else cfg.name + "_repository"
                sources_by_name[name] = deb_repository.declare(name, cfg, integrity)

    for mod in module_ctx.modules:
        for tag in ("download", "ubuntu", "debian"):
            for cfg in getattr(mod.tags, tag):
                interpreter_options = (
                    "fix_relative_interpreter_with_patchelf",
                    "fix_absolute_interpreter_with_patchelf",
                    "fix_shared_interpreter_with_patchelf",
                )
                enabled_options = [option for option in interpreter_options if getattr(cfg, option)]
                if len(enabled_options) > 1:
                    fail("{} sets mutually exclusive options {}".format(cfg.name, ", ".join(enabled_options)))

                input_data = json.encode(_input_data(cfg))
                sources = getattr(cfg, "sources", [cfg.name + "_repository"])
                deb_download.index(
                    name = cfg.name + "_index",
                    apparent_name = cfg.name + "_index",
                    sources = sources,
                    resolved_lock = _fact_lock(module_ctx, cfg, sources_by_name, sources, facts),
                    lockfile = cfg.lockfile,
                    resolve_transitive = cfg.resolve_transitive,
                    input_data = input_data,
                )

                for arch in cfg.architectures:
                    if len(cfg.architectures) > 1:
                        name = "{}_{}".format(cfg.name, arch)
                    else:
                        name = cfg.name

                    deb_download.download(
                        name = name + "_download",
                        apparent_name = name + "_download",
                        index = cfg.name + "_index",
                        architecture = arch,
                        lockfile = cfg.lockfile,
                        input_data = input_data,
                        sources = sources,
                        install_name = name,
                    )

                    deb_install(
                        name = name,
                        apparent_name = name,
                        architecture = arch,
                        source = name + "_download",
                        fix_rpath_with_patchelf = cfg.fix_rpath_with_patchelf,
                        fix_relative_interpreter_with_patchelf = cfg.fix_relative_interpreter_with_patchelf,
                        fix_absolute_interpreter_with_patchelf = cfg.fix_absolute_interpreter_with_patchelf,
                        fix_shared_interpreter_with_patchelf = cfg.fix_shared_interpreter_with_patchelf,
                        patchelf_dirs = cfg.patchelf_dirs + cfg.extra_patchelf_dirs,
                        add_files = cfg.add_files,
                        post_install_cmd = cfg.post_install_cmd,
                        post_install_cmd_reproducible = cfg.post_install_cmd_reproducible,
                        build_file = cfg.build_file,
                        build_file_substitutions = cfg.build_file_substitutions,
                        glob_pattern = cfg.glob_pattern,
                        glob_excludes = cfg.glob_excludes,
                    )

                    if mod.is_root:
                        if module_ctx.is_dev_dependency(cfg):
                            root_direct_dev_deps.append(name)
                        else:
                            root_direct_deps.append(name)

    return module_ctx.extension_metadata(
        reproducible = True,
        root_module_direct_deps = root_direct_deps,
        root_module_direct_dev_deps = root_direct_dev_deps,
        **({"facts": facts} if facts else {})
    )

SOURCE_ATTR = {
    "suites": attr.string_list(
        doc = "Deb suites to download the packages from (see DEB822)",
        mandatory = True,
    ),
    "architectures": attr.string_list(
        doc = "Architectures for which to download the package lists (see DEB822)",
        default = ["amd64"],
    ),
    "components": attr.string_list(
        doc = "Deb components to download the packages from (see DEB822)",
        default = ["main"],
    ),
}

INSTALL_ATTR = {
    "name": attr.string(
        doc = "Base name of the generated repository",
        mandatory = True,
    ),
    "packages": attr.string_list(
        doc = "Packages to download",
        mandatory = True,
    ),
    "lockfile": attr.label(
        doc = "Workspace lockfile to read or create with :lock. Required on Bazel versions without module extension facts.",
    ),
    "resolve_transitive": attr.bool(
        doc = "Whether dependencies of dependencies should be resolved and added to the lockfile.",
        default = True,
    ),
    "fix_rpath_with_patchelf": attr.bool(
        doc = "Whether to fix the RPATH of executables/libraries using `patchelf`",
        default = False,
    ),
    "fix_relative_interpreter_with_patchelf": attr.bool(
        doc = """
            Whether to fix the interpreter of executables using `patchelf`

            Only has an effect if `fix_rpath_with_patchelf` is set to `True`.
            Mutually exclusive with `fix_absolute_interpreter_with_patchelf` and `fix_shared_interpreter_with_patchelf`.
            """,
        default = False,
    ),
    "fix_absolute_interpreter_with_patchelf": attr.bool(
        doc = """
            Whether to absolutize the interpreter while fixing executables/libraries using `patchelf`

            Only has an effect if `fix_rpath_with_patchelf` is set to `True`.
            Mutually exclusive with `fix_relative_interpreter_with_patchelf` and `fix_shared_interpreter_with_patchelf`.

            Note that this will destroy remote-executability and cache-reuse across different systems
            if the path to the source/build directory is not exactly the same.
            """,
        default = False,
    ),
    "fix_shared_interpreter_with_patchelf": attr.bool(
        doc = """
            Whether to point the interpreter at a copy shared by all output bases using `patchelf`

            The generated `defs.bzl` exports its path as `INTERPRETER`.

            Only has an effect if `fix_rpath_with_patchelf` is set to `True`.
            Mutually exclusive with `fix_relative_interpreter_with_patchelf` and `fix_absolute_interpreter_with_patchelf`.

            Note that this will destroy remote-executability and cache-reuse across different systems
            if the path to the output bases is not exactly the same.
            """,
        default = False,
    ),
    "patchelf_dirs": attr.string_list(
        doc = """
            Paths to inspect for executable/library files to fix with `patchelf`

            Note that this will not recursively inspect subdirectories.
            "{arch}" will be replaced by `x86_64` for `amd64`, `aarch64` for `arm64`, `ppc64le` for `ppc64el`, otherwise the architecture name.
            "{multiarch}" expands to `powerpc64le-linux-gnu` for `ppc64el` and `{arch}-linux-gnu` otherwise.
            """,
        default = [
            "lib/{multiarch}",
            "usr/lib/{multiarch}",
            "usr/bin",
        ],
    ),
    "extra_patchelf_dirs": attr.string_list(
        doc = """
            Additional paths to inspect for executable/library files to fix with `patchelf`

            Note that this will not recursively inspect subdirectories.
            "{arch}" will be replaced by `x86_64` for `amd64`, `aarch64` for `arm64`, `ppc64le` for `ppc64el`, otherwise the architecture name.
            "{multiarch}" expands to `powerpc64le-linux-gnu` for `ppc64el` and `{arch}-linux-gnu` otherwise.
            """,
        default = [],
    ),
    "add_files": attr.string_keyed_label_dict(
        doc = """
            Experimental: add files to the install dir.

            The keys are paths into the install dir. The label may
            only refer to a single file.
            "{arch}" in keys will be replaced by `x86_64` for `amd64`, `aarch64` for `arm64`, `ppc64le` for `ppc64el`, otherwise the architecture name.
            """,
        allow_files = True,
        default = {},
    ),
    "post_install_cmd": attr.string_list_dict(
        doc = """
            Experimental: run a command after the install.

            The keys are the unused, the values the command to run as given to `rctx.execute()`.
            """,
        default = {},
    ),
    "post_install_cmd_reproducible": attr.bool(
        doc = """
            Whether the `post_install_cmd` commands produce the same output on every run.

            An install that runs `post_install_cmd` is not cached in the repository contents
            cache unless this is set. Set it only if the commands write the same files given
            the same packages, whatever the path of the output base, the host or the time.

            Only has an effect if `post_install_cmd` is set.
            """,
        default = False,
    ),
    "build_file": attr.label(
        doc = "Experimental: BUILD.bazel template for the generated install dir.",
        default = "//apt:install.BUILD.bazel.tmpl",
    ),
    "build_file_substitutions": attr.string_dict(
        doc = "Experimental: additional substitutions to apply to the `build_file` template.",
        default = {},
    ),
    "glob_pattern": attr.string_list(
        doc = "Experimental: `glob()` pattern for the default `build_file` template.",
        default = ["**"],
    ),
    "glob_excludes": attr.string_list(
        doc = "Experimental: `glob()` pattern excludes for the default `build_file` template.",
        default = ["usr/share/man/**"],
    ),
}

INSTALL_DOC = """
Download/extract a set of `packages` from the Ubuntu/Debian repositories.

The packages are only extracted, no install hooks will be executed.
In most cases you need to consider how to handle library paths. See the
[Handle Library Paths](../README.md#handle-library-paths) for details.

A configured `lockfile` takes precedence. If the file is missing or stale,
run `bazel run @<install>//:lock` to generate it.

With `lockfile` omitted, Bazel 8.5 and newer store the resolved packages in
`MODULE.bazel.lock`. Commit that file to share the pins. Earlier Bazel
versions require `lockfile`.

To export a standalone copy to a path of your choice, run
`bazel run @<install>//:lock -- DESTINATION`. Relative destinations are
resolved from the directory where you run Bazel.
"""

SOURCE_DOC = """
Define a Debian/Ubuntu repository to download from.

The `suites`, `architectures`, `components`, `uri` parameters roughly follow
[DEB822](https://manpages.debian.org/unstable/apt/sources.list.5.en.html#DEB822-STYLE_FORMAT).
This allows you copy and adapt from the sources.list.

For example
```
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie
Components: main
Architectures: amd64 armel
```

would be translated into
```
apt.{tag}(
    ...
    architectures = ["amd64", "armel"],
    components = ["main"],
    suites = ["trixie"],
    uri = "http://deb.debian.org/debian",
    ...
)
```

It is strogly advised to use archive URLs to ensure stability of the
retrieved package index files to be able to re-generate the same lockfiles.
- Ubuntu: https://snapshot.ubuntu.com/ubuntu/20250115T150000Z
- Debian: https://snapshot.debian.org/archive/debian/20250115T150000Z


Multiple `{tag}()` tags are allowed but need unique names.
"""

index_integrity = tag_class(
    doc = """
    Optional tag to extend the list of integrity hashes for the package index URLs.
    """,
    attrs = {
        "integrities": attr.string_dict(
            doc = "URL -> integrity mapping for the package index URLs",
            mandatory = True,
        ),
    },
)

source = tag_class(
    doc = SOURCE_DOC.format(tag = "source"),
    attrs = SOURCE_ATTR | {
        "name": attr.string(
            doc = "Name of the generated repository",
            mandatory = True,
        ),
        "uri": attr.string(
            doc = "Deb mirror to download the packages from (see URIs in DEB822 but only allows what basel supports)",
            mandatory = True,
        ),
    },
)
download = tag_class(
    doc = INSTALL_DOC,
    attrs = INSTALL_ATTR | {
        "sources": attr.string_list(
            doc = "Names of source() repositories to download packages from",
            mandatory = True,
        ),
        "architectures": attr.string_list(
            doc = "Architectures for which to create the install (defaults to architectures from `sources` if not given)",
        ),
    },
)
ubuntu = tag_class(
    doc = INSTALL_DOC + "" + SOURCE_DOC.format(tag = "ubuntu"),
    attrs = INSTALL_ATTR | SOURCE_ATTR | {
        "uri": attr.string(
            doc = "Deb mirror to download the packages from (see URIs in DEB822 but only allows what basel supports)",
            default = DEFAULT_UBUNTU_URL,
        ),
    },
)
debian = tag_class(
    doc = INSTALL_DOC + "" + SOURCE_DOC.format(tag = "debian"),
    attrs = INSTALL_ATTR | SOURCE_ATTR | {
        "uri": attr.string(
            doc = "Deb mirror to download the packages from (see URIs in DEB822 but only allows what basel supports)",
            default = DEFAULT_DEBIAN_URL,
        ),
    },
)

DO_NOT_DEPEND_ON_THIS_TEST_ONLY = struct(fact_lock = _fact_lock)

apt = module_extension(
    implementation = _apt_extension,
    tag_classes = {
        "index_integrity": index_integrity,
        "source": source,
        "download": download,
        "ubuntu": ubuntu,
        "debian": debian,
    },
)
