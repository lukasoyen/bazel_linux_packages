"repository rule for downloading and uncompressing debian archive files"

load("@bazel_skylib//lib:paths.bzl", "paths")
load("//apt/private:deb_repository.bzl", "deb_repository")
load("//apt/private:deb_resolver.bzl", "dependency_resolver")
load("//apt/private:lockfile.bzl", "lockfile")
load("//apt/private:util.bzl", "util")
load("//apt/private:version_constraint.bzl", "version_constraint")

def _resolve(rctx, input_data, resolver, architectures, packages, include_transitive):
    lockf = lockfile.empty(rctx, input_data)
    for arch in architectures:
        rctx.report_progress("Resolving package constraints for {}".format(arch))
        dep_constraint_set = {}
        for dep_constraint in packages:
            if dep_constraint in dep_constraint_set:
                fail("Duplicate package, {}. Please remove it from your packages".format(dep_constraint))
            dep_constraint_set[dep_constraint] = True

            constraint = version_constraint.parse_depends(dep_constraint).pop()

            rctx.report_progress("Resolving %s" % dep_constraint)
            (package, dependencies, unmet_dependencies) = resolver.resolve_all(
                name = constraint["name"],
                version = constraint["version"],
                arch = arch,
                requested_packages = packages,
                include_transitive = include_transitive,
            )

            if not package:
                fail("Unable to locate package `%s`" % dep_constraint)

            if len(unmet_dependencies):
                # buildifier: disable=print
                util.warning(rctx, "Following dependencies could not be resolved for %s: %s" % (constraint["name"], ",".join([up[0] for up in unmet_dependencies])))

            lockf.add_package(package, arch)

            for dep in dependencies:
                lockf.add_package(dep, arch)
                lockf.add_package_dependency(package, dep, arch)
    return lockf

def _get_source(rctx, sources):
    source_objs = []
    for name in sources:
        source = util.get_repo_path(rctx, name, "source.json")
        obj = json.decode(rctx.read(rctx.path(source)))
        source_objs.append(obj)
    return source_objs

def _get_input_data_with_sources(rctx):
    input_data = json.decode(rctx.attr.input_data)

    # Mirrors only add download locations for the same files, so they are
    # not part of the lockfile.
    input_data["sources"] = [
        {key: value for (key, value) in source.items() if key != "mirrors"}
        for source in _get_source(rctx, rctx.attr.sources)
    ]
    return input_data

def _get_mirrors(rctx):
    mirrors = {}
    for source in _get_source(rctx, rctx.attr.sources):
        uri_mirrors = mirrors.setdefault(source["uri"], [])
        for mirror in source["mirrors"]:
            if mirror not in uri_mirrors:
                uri_mirrors.append(mirror)
    return mirrors

def _package_urls(url, mirrors):
    # Package URLs in the lockfile start with the `uri` of their source.
    # Prefer the longest match in case one `uri` is a prefix of another.
    match = ""
    for uri in mirrors:
        if url.startswith(uri + "/") and len(uri) > len(match):
            match = uri
    if not match:
        return [url]
    return [url] + [mirror + url[len(match):] for mirror in mirrors[match]]

_INDEX_BUILD_TMPL = """
load("@rules_shell//shell:sh_binary.bzl", "sh_binary")

filegroup(
    name = "lockfile",
    srcs = ["lock.json"],
    tags = ["manual"],
)

sh_binary(
    name = "lock",
    srcs = ["copy.sh"],
    data = ["lock.json"],
    tags = ["manual"],
    args = ["$(location :lock.json)"],
    visibility = ["//visibility:public"]
)
"""

def _deb_index_impl(rctx):
    workspace_relative_path = "{}{}".format(
        "{}/".format(rctx.attr.lockfile.package) if rctx.attr.lockfile.package else "",
        rctx.attr.lockfile.name,
    )

    rctx.file(
        "copy.sh",
        rctx.read(rctx.attr._copy_sh_tmpl).format(
            workspace_relative_path = workspace_relative_path,
        ),
        executable = True,
    )

    resolver = dependency_resolver.new(
        [
            deb_repository.new(rctx, util.get_repo_path(rctx, source, "index.json"))
            for source in rctx.attr.sources
        ],
    )

    lockf = _resolve(
        rctx,
        _get_input_data_with_sources(rctx),
        resolver,
        rctx.attr.architectures,
        rctx.attr.packages,
        rctx.attr.resolve_transitive,
    )
    lockf.write("lock.json")

    rctx.file(
        "BUILD.bazel",
        _INDEX_BUILD_TMPL,
        executable = False,
    )

_BUILD_TMPL = """
alias(
    name="lock",
    actual="@{}//:lock",
    visibility = ["//visibility:public"]
)
"""

def _find_data_file(rctx, folder, package_key):
    # Debian data.tar files can be:
    #  - .tar uncompressed, supported since dpkg 1.10.24
    #  - .tar compressed with
    #    *  gzip: .gz
    #    * bzip2: .bz2, supported since dpkg 1.10.24
    #    *  lzma: .lzma, supported since dpkg 1.13.25
    #    *    xz: .xz, supported since dpkg 1.15.6
    #    *  zstd: .zst, supported since dpkg 1.21.18
    for ext in (".zst", ".xz", ".lzma", ".bz2", ".gz", ""):
        path = "{}/{}/data.tar{}".format(folder, package_key, ext)
        if rctx.path(path).exists:
            return path
    fail("{}: unable to find data file for {}".format(rctx.name, package_key))

def _decompress_data_file(rctx, host_zstd, path):
    (output, ext) = paths.split_extension(path)
    if ext == ".bzip2":
        fail("{}: unsupported bzip2 compression for {}".format(rctx.name, path))

    cmd = [host_zstd, "--decompress", "--force", "-o", output, path]
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to decompress data file: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    return output

def _extract_packages(rctx, lockf, mirrors):
    host_zstd = util.get_host_tool(rctx, "zstd", "zstd")
    data_files = dict()

    package_folder = "packages"

    # Queue downloads up front; Bazel limits how many run concurrently.
    downloads = []
    for package in lockf.packages():
        if package["arch"] != rctx.attr.architecture:
            continue

        package_key = lockfile.make_package_key(
            package["name"],
            package["version"],
            package["arch"],
        )
        rctx.report_progress("Downloading package {}".format(package["name"]))
        archive = "{}/{}.deb".format(package_folder, package_key)
        download = rctx.download(
            _package_urls(package["url"], mirrors),
            sha256 = package["sha256"],
            output = archive,
            block = False,
        )
        downloads.append((package, package_key, archive, download))

    for (package, package_key, archive, download) in downloads:
        download.wait()
        rctx.report_progress("Extracting package {}".format(package["name"]))
        rctx.extract(
            archive,
            output = "{}/{}".format(package_folder, package_key),
        )
        rctx.delete(archive)

        path = _find_data_file(rctx, package_folder, package_key)
        if not path.endswith(".tar"):
            path = _decompress_data_file(rctx, host_zstd, path)

        arch = package["arch"]
        if arch not in data_files:
            data_files[arch] = []

        # The label is written to JSON and later read from another repo mapping context.
        # buildifier: disable=canonical-repository
        data_files[arch].append("@@{}//:{}".format(rctx.name, path))
    return data_files

def _deb_download_impl(rctx):
    data_files = []

    # Ensure the repository gets restarted once the lockfile exists.
    rctx.watch(rctx.attr.lockfile)

    lock_cmd = "bazel run @{}//:lock".format(rctx.attr.install_name)
    if not rctx.path(rctx.attr.lockfile).exists:
        util.warning(
            rctx,
            "Lockfiles need to be created. Please run:\n" + lock_cmd,
        )
    else:
        lockf = lockfile.from_json(rctx, rctx.read(rctx.attr.lockfile))
        if not lockf.input_data_equals(_get_input_data_with_sources(rctx)):
            util.warning(
                rctx,
                "Lockfiles need to be recreated. Please run:\n" + lock_cmd,
            )
        else:
            data_files = _extract_packages(rctx, lockf, _get_mirrors(rctx))

    rctx.file(
        "index.json",
        json.encode_indent(data_files),
        executable = False,
    )
    rctx.file(
        "BUILD.bazel",
        _BUILD_TMPL.format(rctx.attr.index),
        executable = False,
    )

_deb_index = repository_rule(
    implementation = _deb_index_impl,
    attrs = {
        "apparent_name": attr.string(mandatory = True),
        "sources": attr.string_list(mandatory = True),
        "architectures": attr.string_list(mandatory = True),
        "packages": attr.string_list(mandatory = True),
        "lockfile": attr.label(mandatory = True),
        "resolve_transitive": attr.bool(default = True),
        "input_data": attr.string(mandatory = True),
        "_copy_sh_tmpl": attr.label(
            default = "//apt/private:copy.sh.tmpl",
            doc = "INTERNAL, DO NOT USE",
        ),
    },
)
_deb_download = repository_rule(
    implementation = _deb_download_impl,
    attrs = {
        "apparent_name": attr.string(mandatory = True),
        "lockfile": attr.label(mandatory = True),
        "index": attr.string(mandatory = True),
        "architecture": attr.string(mandatory = True),
        "input_data": attr.string(mandatory = True),
        "sources": attr.string_list(mandatory = True),
        "install_name": attr.string(mandatory = True),
    },
)

deb_download = struct(
    index = _deb_index,
    download = _deb_download,
)

DO_NOT_DEPEND_ON_THIS_TEST_ONLY = struct(
    extract_packages = _extract_packages,
    get_input_data_with_sources = _get_input_data_with_sources,
    get_mirrors = _get_mirrors,
)
