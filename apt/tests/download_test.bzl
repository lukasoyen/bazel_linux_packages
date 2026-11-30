"Unit tests for package download scheduling and extraction."

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//apt/private:deb_download.bzl", deb_download = "DO_NOT_DEPEND_ON_THIS_TEST_ONLY")
load("//apt/private:lockfile.bzl", "lockfile")

def _package(name, arch = "amd64"):
    return {
        "name": name,
        "version": "1.0+test",
        "arch": arch,
        "url": "https://example.invalid/{}.deb".format(name),
        "sha256": "a" * 64,
    }

def _extract(env, packages, compressed = False, mirrors = {}, expected_urls = None):
    selected = [package for package in packages if package["arch"] == "amd64"]
    downloads = []
    ready = []
    extracted = []
    deleted = []
    commands = []

    def download(url, sha256, output, block = True):
        asserts.false(env, block, "Package downloads must be nonblocking")
        downloads.append((url, sha256, output))

        def wait():
            asserts.equals(env, len(selected), len(downloads), "Queue every package before waiting")
            ready.append(output)

        return struct(wait = wait)

    def extract(archive, output):
        asserts.true(env, archive in ready, "Wait for the archive before extracting it")
        extracted.append(output)

    def delete(archive):
        asserts.true(env, archive[:-4] in extracted, "Extract the archive before deleting it")
        deleted.append(archive)

    def path(value):
        if type(value) == "Label":
            return "/zstd"
        suffix = "/data.tar.gz" if compressed else "/data.tar"
        return struct(exists = value.endswith(suffix))

    def execute(command):
        if command == ["uname", "-m"]:
            return struct(stdout = "x86_64\n")
        commands.append(command)
        return struct(return_code = 0)

    rctx = struct(
        name = "download_test",
        attr = struct(architecture = "amd64"),
        os = struct(name = "linux", arch = "amd64"),
        download = download,
        extract = extract,
        delete = delete,
        path = path,
        execute = execute,
        report_progress = lambda message: None,
    )
    actual = deb_download.extract_packages(rctx, struct(packages = lambda: packages), mirrors)
    expected_downloads = []
    expected_outputs = []
    expected_commands = []
    expected_labels = []
    for package in selected:
        output = "packages/{}".format(lockfile.make_package_key(package["name"], package["version"], package["arch"]))
        urls = expected_urls[package["name"]] if expected_urls else [package["url"]]
        expected_downloads.append((urls, package["sha256"], output + ".deb"))
        expected_outputs.append(output)
        expected_commands.append(["/zstd", "--decompress", "--force", "-o", output + "/data.tar", output + "/data.tar.gz"])

        # buildifier: disable=canonical-repository
        expected_labels.append("@@download_test//:{}/data.tar".format(output))

    asserts.equals(env, expected_downloads, downloads)
    asserts.equals(env, expected_outputs, extracted)
    asserts.equals(env, [output + ".deb" for output in expected_outputs], deleted)
    asserts.equals(env, expected_commands if compressed else [], commands)
    asserts.equals(env, {"amd64": expected_labels} if selected else {}, actual)

def _parallel_downloads_test(ctx):
    env = unittest.begin(ctx)
    packages = [_package("z-first"), _package("skip", "arm64"), _package("a-last")]
    _extract(env, packages)
    _extract(env, packages, compressed = True)
    return unittest.end(env)

parallel_downloads_test = unittest.make(_parallel_downloads_test)

def _other_architecture_test(ctx):
    env = unittest.begin(ctx)
    _extract(env, [_package("skip", "arm64")])
    return unittest.end(env)

other_architecture_test = unittest.make(_other_architecture_test)

def _mirrors_test(ctx):
    env = unittest.begin(ctx)
    packages = [
        dict(_package("main"), url = "https://snapshot.invalid/ubuntu/pool/main/m/main.deb"),
        dict(_package("nested"), url = "https://snapshot.invalid/ubuntu/nested/pool/n.deb"),
        dict(_package("prefix"), url = "https://snapshot.invalid/ubuntu-ports/pool/p.deb"),
        _package("other"),
    ]
    _extract(
        env,
        packages,
        mirrors = {
            "https://snapshot.invalid/ubuntu": ["https://a.invalid/ubuntu", "https://b.invalid"],
            "https://snapshot.invalid/ubuntu/nested": ["https://c.invalid/nested"],
            "https://snapshot.invalid/ubuntu-ports": [],
        },
        expected_urls = {
            "main": [
                "https://snapshot.invalid/ubuntu/pool/main/m/main.deb",
                "https://a.invalid/ubuntu/pool/main/m/main.deb",
                "https://b.invalid/pool/main/m/main.deb",
            ],
            "nested": [
                "https://snapshot.invalid/ubuntu/nested/pool/n.deb",
                "https://c.invalid/nested/pool/n.deb",
            ],
            "prefix": ["https://snapshot.invalid/ubuntu-ports/pool/p.deb"],
            "other": ["https://example.invalid/other.deb"],
        },
    )
    return unittest.end(env)

mirrors_test = unittest.make(_mirrors_test)

def _source_rctx(sources):
    files = {}
    for (i, source) in enumerate(sources):
        # buildifier: disable=canonical-repository
        files[str(Label("@@test_source_{}//:source.json".format(i)))] = json.encode(source)
    return struct(
        attr = struct(
            name = "test_index",
            apparent_name = "test_index",
            sources = ["test_source_{}".format(i) for i in range(len(sources))],
            input_data = json.encode({"packages": ["busybox"]}),
        ),
        path = lambda label: str(label),
        read = lambda path: files[path],
    )

def _mirrors_not_in_lockfile_test(ctx):
    env = unittest.begin(ctx)
    source = {"suites": ["focal"], "uri": "https://snapshot.invalid/ubuntu"}
    with_mirrors = _source_rctx([dict(source, mirrors = ["https://a.invalid/ubuntu"])])
    asserts.equals(
        env,
        {"packages": ["busybox"], "sources": [source]},
        deb_download.get_input_data_with_sources(with_mirrors),
    )
    asserts.equals(
        env,
        deb_download.get_input_data_with_sources(_source_rctx([source])),
        deb_download.get_input_data_with_sources(with_mirrors),
    )
    return unittest.end(env)

mirrors_not_in_lockfile_test = unittest.make(_mirrors_not_in_lockfile_test)

def _mirrors_merged_by_uri_test(ctx):
    env = unittest.begin(ctx)
    uri = "https://snapshot.invalid/ubuntu"
    rctx = _source_rctx([
        {"suites": ["focal"], "uri": uri, "mirrors": ["https://a.invalid", "https://b.invalid"]},
        {"suites": ["jammy"], "uri": uri, "mirrors": ["https://b.invalid", "https://c.invalid"]},
        {"suites": ["focal"], "uri": "https://other.invalid", "mirrors": []},
    ])
    asserts.equals(
        env,
        {
            uri: ["https://a.invalid", "https://b.invalid", "https://c.invalid"],
            "https://other.invalid": [],
        },
        deb_download.get_mirrors(rctx),
    )
    return unittest.end(env)

mirrors_merged_by_uri_test = unittest.make(_mirrors_merged_by_uri_test)

def download_tests():
    "Creates the package download tests."
    parallel_downloads_test(name = "package_download/parallel_downloads")
    other_architecture_test(name = "package_download/other_architecture")
    mirrors_test(name = "package_download/mirrors")
    mirrors_not_in_lockfile_test(name = "package_download/mirrors_not_in_lockfile")
    mirrors_merged_by_uri_test(name = "package_download/mirrors_merged_by_uri")
