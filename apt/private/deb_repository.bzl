"https://wiki.debian.org/DebianRepository"

load(":util.bzl", "util")
load(":version_constraint.bzl", "version_constraint")

# Try the most common index formats first. Keep the archive for Bazel's cache
# and overwrite the decompressed Packages file on a retry.
_DECOMPRESS = {
    ".xz": ["xz", "-d", "-k", "-f"],
    ".gz": ["gzip", "-d", "-k", "-f"],
    ".bz2": ["bzip2", "-d", "-k", "-f"],
    "": ["true"],
}

def _index_url(uri, dist, comp, arch):
    return "{}/dists/{}/{}/binary-{}/Packages".format(uri, dist, comp, arch)

def _fetch_package_index(rctx, url, dist, comp, arch, integrity, check_for_failure = True):
    target_triple = "{dist}/{comp}/{arch}".format(dist = dist, comp = comp, arch = arch)
    base_url = _index_url(url, dist, comp, arch)
    busybox = util.get_host_tool(rctx, "busybox", "bin/busybox")
    failed_attempts = []

    updated_integrity = {}

    for (ext, cmd) in _DECOMPRESS.items():
        output = "{}/Packages{}".format(target_triple, ext)
        dist_url = base_url + ext
        download = rctx.download(
            url = dist_url,
            output = output,
            integrity = integrity.get(dist_url, ""),
            allow_fail = True,
        )
        decompress_r = None
        if download.success:
            decompress_r = rctx.execute([busybox] + cmd + [output])
            if decompress_r.return_code == 0:
                updated_integrity[dist_url] = download.integrity
                break

        # Failed downloads can leave partial files. Do not include those in a
        # reproducible repository when a later archive format succeeds.
        if hasattr(rctx, "delete"):  # Module extensions already use a scratch directory.
            rctx.delete(output)
            rctx.delete("{}/Packages".format(target_triple))
        failed_attempts.append((dist_url, download, decompress_r))

    if check_for_failure and len(failed_attempts) == len(_DECOMPRESS):
        attempt_messages = []
        for (url, download, decompress) in failed_attempts:
            reason = "unknown"
            if not download.success:
                reason = "Download failed. See warning above for details."
            elif decompress.return_code != 0:
                reason = "Decompression failed with non-zero exit code.\n\n{}\n{}".format(decompress.stderr, decompress.stdout)

            attempt_messages.append("""\n*) Failed '{}'\n\n{}""".format(url, reason))

        fail("""
** Tried to download {} different package indices and all failed.

{}
        """.format(len(failed_attempts), "\n".join(attempt_messages)))

    return ("{}/Packages".format(target_triple), updated_integrity)

def _parse_repository(state, contents, root):
    last_key = ""
    pkg = {}
    for group in contents.split("\n\n"):
        for line in group.split("\n"):
            if line.strip() == "":
                continue
            if line[0] == " ":
                pkg[last_key] += "\n" + line
                continue

            # This allows for (more) graceful parsing of Package metadata (such as X-* attributes)
            # which may contain patterns that are non-standard. This logic is intended to closely follow
            # the Debian team's parser logic:
            # * https://salsa.debian.org/python-debian-team/python-debian/-/blob/master/src/debian/deb822.py?ref_type=heads#L788
            split = line.split(": ", 1)
            key = split[0]
            value = ""

            if len(split) == 2:
                value = split[1]

            if not last_key and len(pkg) == 0 and key != "Package":
                fail("Invalid debian package index format. Expected 'Package' as first key, got '{}'".format(key))

            last_key = key
            pkg[key] = value

        if len(pkg.keys()) != 0:
            pkg["Root"] = root
            _add_package(state, pkg)
            last_key = ""
            pkg = {}

def _add_package(state, package):
    util.set_dict(
        state.packages,
        value = package,
        keys = (package["Architecture"], package["Package"], package["Version"]),
    )

    # https://www.debian.org/doc/debian-policy/ch-relationships.html#virtual-packages-provides
    if "Provides" in package:
        for virtual in version_constraint.parse_depends(package["Provides"]):
            providers = util.get_dict(
                state.virtual_packages,
                (package["Architecture"], virtual["name"]),
                [],
            )

            # If multiple versions of a package expose the same virtual package,
            # we should only keep a single reference for the one with greater
            # version.
            for (i, (provider, provided_version)) in enumerate(providers):
                if package["Package"] == provider["Package"] and (
                    virtual["version"] == provided_version
                ):
                    if version_constraint.relop(
                        package["Version"],
                        provider["Version"],
                        ">>",
                    ):
                        providers[i] = (package, virtual["version"])

                    # Return since we found the same package + version.
                    return

            # Otherwise, first time encountering package.
            providers.append((package, virtual["version"]))
            util.set_dict(
                state.virtual_packages,
                providers,
                (package["Architecture"], virtual["name"]),
            )

def _virtual_packages(state, name, arch):
    return util.get_dict(state.virtual_packages, [arch, name], [])

def _package_versions(state, name, arch):
    return util.get_dict(state.packages, [arch, name], {}).keys()

def _package(state, name, version, arch):
    return util.get_dict(state.packages, keys = (arch, name, version))

def _read_repository(mctx, files):
    state = struct(
        packages = dict(),
        virtual_packages = dict(),
    )

    for package_lst, uri in files.items():
        # TODO: this is expensive to perform.
        mctx.report_progress("Parsing package index {}".format(package_lst))
        _parse_repository(state, mctx.read(package_lst), uri)

    return struct(
        package_versions = lambda **kwargs: _package_versions(state, **kwargs),
        virtual_packages = lambda **kwargs: _virtual_packages(state, **kwargs),
        package = lambda **kwargs: _package(state, **kwargs),
    )

def _index_files(ctx, index):
    return {Label(label): uri for label, uri in json.decode(ctx.read(index)).items()}

def _create(ctx, index):
    return _read_repository(ctx, _index_files(ctx, index))

def _new_integrities(integrities, updates):
    result = dict()
    for (url, integrity) in updates.items():
        if not integrities.get(url):
            result[url] = integrity
    return result

INTEGRITY_ERROR = """
Please add the following to your `MODULE.bazel` to make downloading the
package indices reproducible.

apt.index_integrity(
    integrities = {integrities}
)
"""

def _source_data(cfg):
    return {
        "suites": cfg.suites,
        "architectures": cfg.architectures,
        "components": cfg.components,
        "uri": cfg.uri.rstrip("/"),
    }

def _indices(cfg):
    return [(dist, comp, arch) for dist in cfg.suites for arch in cfg.architectures for comp in cfg.components]

def _fetch_indices(rctx, cfg, pins = None):
    package_files = {}
    integrity = {}
    uri = cfg.uri.rstrip("/")
    for dist, comp, arch in _indices(cfg):
        rctx.report_progress("Fetching package index: {}/{} for {}".format(dist, comp, arch))
        output, updates = _fetch_package_index(rctx, uri, dist, comp, arch, pins or {}, check_for_failure = pins != None)
        integrity.update(updates)
        package_files[output] = uri

    updated_integrity = _new_integrities(pins, integrity) if pins != None else {}
    if updated_integrity:
        msg = INTEGRITY_ERROR.format(
            integrities = json.encode_indent(
                updated_integrity,
                prefix = " " * 4,
                indent = " " * 4,
            ),
        )
        fail(msg)

    # Match the order of paths in the serialized index.json.
    return {path: package_files[path] for path in sorted(package_files)}, integrity

def _fetch_impl(rctx):
    files, _ = _fetch_indices(rctx, rctx.attr, rctx.attr.integrity)

    # The labels are later read from another repo mapping context.
    # buildifier: disable=canonical-repository
    package_files = {"@@{}//:{}".format(rctx.name, path): uri for path, uri in files.items()}
    rctx.file("source.json", json.encode_indent(_source_data(rctx.attr)), executable = False)

    rctx.file(
        "index.json",
        json.encode_indent(package_files),
        executable = False,
    )
    rctx.file(
        "BUILD.bazel",
        executable = False,
    )

    if hasattr(rctx, "repo_metadata"):
        return rctx.repo_metadata(reproducible = True)
    return None

FETCH_ATTR = {
    "suites": attr.string_list(mandatory = True),
    "integrity": attr.string_dict(mandatory = True),
    "architectures": attr.string_list(mandatory = True),
    "components": attr.string_list(mandatory = True),
    "uri": attr.string(mandatory = True),
}

_fetch = repository_rule(
    implementation = _fetch_impl,
    attrs = FETCH_ATTR,
)

def _index_integrities_impl(rctx):
    _, integrity = _fetch_indices(rctx, rctx.attr)
    rctx.file(
        "integrity.json",
        json.encode_indent(integrity),
        executable = False,
    )
    rctx.file(
        "BUILD.bazel",
        'exports_files(["integrity.json"])',
        executable = False,
    )

index_integrities = repository_rule(
    implementation = _index_integrities_impl,
    attrs = {
        "suites": attr.string_list(mandatory = True),
        "architectures": attr.string_list(mandatory = True),
        "components": attr.string_list(mandatory = True),
        "uri": attr.string(mandatory = True),
    },
)

def _declare_source(name, cfg, integrity):
    source = _source_data(cfg)
    pins = {}
    for dist, comp, arch in _indices(cfg):
        base = _index_url(source["uri"], dist, comp, arch)
        for ext in _DECOMPRESS:
            url = base + ext
            if integrity.get(url):
                pins[url] = integrity[url]

    _fetch(name = name, integrity = pins, **source)

    def read(ctx):
        files, _ = _fetch_indices(ctx, cfg, pins)
        return _read_repository(ctx, files)

    return struct(data = source, fingerprint = pins, read = read)

def _external_source(ctx, name):
    data = json.decode(ctx.read(Label(name + "//:source.json")))
    files = _index_files(ctx, Label(name + "//:index.json"))

    # An external source supplies its own indices. Track their contents even if
    # their labels and source.json stay the same.
    busybox = util.get_host_tool(ctx, "busybox", "bin/busybox")
    hashes = []
    for label, uri in files.items():
        path = ctx.path(label)
        ctx.watch(path)
        result = ctx.execute([busybox, "sha256sum", path])
        if result.return_code:
            fail(result.stderr)
        hashes.append([uri, result.stdout.split(" ")[0]])

    return struct(
        data = data,
        fingerprint = hashes,
        read = lambda ctx: _read_repository(ctx, files),
    )

deb_repository = struct(
    declare = _declare_source,
    fetch = _fetch,
    external_source = _external_source,
    new = _create,
)

# TESTONLY: DO NOT DEPEND ON THIS
def _create_test_only():
    state = struct(
        packages = dict(),
        virtual_packages = dict(),
    )

    def reset():
        state.packages.clear()
        state.virtual_packages.clear()

    return struct(
        package_versions = lambda **kwargs: _package_versions(state, **kwargs),
        virtual_packages = lambda **kwargs: _virtual_packages(state, **kwargs),
        package = lambda **kwargs: _package(state, **kwargs),
        parse_repository = lambda contents: _parse_repository(state, contents, "http://nowhere"),
        packages = state.packages,
        reset = reset,
    )

DO_NOT_DEPEND_ON_THIS_TEST_ONLY = struct(
    new = _create_test_only,
)
