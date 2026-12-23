"""Interfaces for rule authors to use in custom rules"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("//python:py_executable_info.bzl", "PyExecutableInfo")
load("//python:py_info.bzl", "PyInfo")

_TOOLCHAIN_TYPE = str(Label("//python/venv:toolchain_type"))

def _create_dep_info(*, ctx, deps):
    """Construct dependency info required for building `PyInfo`

    Args:
        ctx (ctx): The rule's context object.
        deps (list): A list of python dependency targets

    Returns:
        struct: Dependency info.
    """
    runfiles = ctx.runfiles()
    import_workspaces = []
    imports = []
    srcs = []
    pyi_files = []
    for dep in deps:
        runfiles = runfiles.merge(dep[DefaultInfo].default_runfiles)

        # `rules_python` accepts `CcInfo` only targets in `deps`. They have
        # nothing to import so only their runfiles are of interest.
        if PyInfo not in dep:
            continue

        info = dep[PyInfo]
        srcs.append(info.transitive_sources)
        imports.append(info.imports)
        pyi_files.append(getattr(info, "transitive_pyi_files", depset()))
        workspace_name = dep.label.workspace_name
        if not workspace_name:
            workspace_name = ctx.workspace_name
        import_workspaces.append(workspace_name)

    return struct(
        # https://rules-python.readthedocs.io/en/latest/api/rules_python/python/private/py_info.html#PyInfo.imports
        transitive_imports = depset(import_workspaces, transitive = imports),
        # https://rules-python.readthedocs.io/en/latest/api/rules_python/python/private/py_info.html#PyInfo.transitive_sources
        transitive_sources = depset(transitive = srcs, order = "postorder"),
        # https://rules-python.readthedocs.io/en/latest/api/rules_python/python/private/py_info.html#PyInfo.transitive_pyi_files
        transitive_pyi_files = depset(transitive = pyi_files),
        # Runfiles from dependencies.
        runfiles = runfiles,
    )

def _get_imports(*, ctx, imports, transitive_imports):
    """Determine the import paths from a target's `imports` attribute.

    Args:
        ctx (ctx): The rule's context object.
        imports (list): A list of import paths.
        transitive_imports (depset): Resolved imports form transitive dependencies.

    Returns:
        depset: A set of the resolved import paths.
    """
    workspace_name = ctx.label.workspace_name
    if not workspace_name:
        workspace_name = ctx.workspace_name

    import_root = "{}/{}".format(workspace_name, ctx.label.package).rstrip("/")

    result = [workspace_name]
    for import_str in imports:
        import_str = ctx.expand_make_variables("imports", import_str, {})
        if import_str.startswith("/"):
            continue

        # To prevent "escaping" out of the runfiles tree, we normalize
        # the path and ensure it doesn't have up-level references.
        import_path = paths.normalize("{}/{}".format(import_root, import_str))
        if import_path.startswith("../") or import_path == "..":
            fail("Path '{}' references a path above the execution root".format(
                import_str,
            ))
        result.append(import_path)

    return depset(result, transitive = [transitive_imports], order = "preorder")

def _create_py_info(*, ctx, imports, srcs, dep_info = None, pyi_srcs = None, pyi_deps = None):
    """Construct a `PyInfo` provider

    Args:
        ctx (ctx): The rule's context object.
        imports (list): The raw `imports` attribute.
        srcs (list): A list of python (`.py`) source files.
        dep_info (struct, optional): Dependency info from the current target.
        pyi_srcs (list, optional): A list of type definition (`.pyi`) files for `srcs`.
        pyi_deps (list, optional): Targets that are only needed for type checking. Nothing
            from them is available at runtime.

    Returns:
        PyInfo: A `PyInfo` provider.
    """
    if not dep_info:
        dep_info = _create_dep_info(ctx = ctx, deps = [])

    pyi_srcs = pyi_srcs or []
    transitive_pyi_files = [
        # Dependency info made by hand may predate this field.
        getattr(dep_info, "transitive_pyi_files", depset()),
    ] + [
        getattr(dep[PyInfo], "transitive_pyi_files", depset())
        for dep in (pyi_deps or [])
        if PyInfo in dep
    ]

    return PyInfo(
        # https://rules-python.readthedocs.io/en/latest/api/rules_python/python/private/py_info.html#PyInfo.direct_pyi_files
        direct_pyi_files = depset(pyi_srcs),
        # https://rules-python.readthedocs.io/en/latest/api/rules_python/python/private/py_info.html#PyInfo.transitive_pyi_files
        transitive_pyi_files = depset(pyi_srcs, transitive = transitive_pyi_files),
        # https://bazel.build/rules/lib/providers/PyInfo#imports
        imports = _get_imports(
            ctx = ctx,
            imports = imports,
            transitive_imports = dep_info.transitive_imports,
        ),
        # https://bazel.build/rules/lib/providers/PyInfo#transitive_sources
        transitive_sources = depset(
            srcs,
            transitive = [dep_info.transitive_sources],
            order = "postorder",
        ),
    )

def create_venv_config_info(*, label, name, imports, static_repos = None, interpreter_args = None):
    """Construct info used to create venvs.

    Args:
        label (Label): The label of the target that owns the venv.
        name (str): The name for the venv.
        imports (List): A list of import paths to write to `.pth` files.
        static_repos (List, optional): Repos whose files are all source (no generated outputs).
            When set, the process wrapper will resolve `.pth` entries for these repos
            directly from the external directory instead of the runfiles collection.
        interpreter_args (List, optional): Arguments for the venv's interpreter, placed
            before the entrypoint.

    Returns:
        struct: the data.
    """
    data = {
        "label": str(label),
        "name": name,
        "pth": [
            "{{runfiles_dir}}/{}".format(import_dir)
            for import_dir in imports
        ],
    }
    if static_repos:
        data["static_repos"] = static_repos
    if interpreter_args:
        data["interpreter_args"] = interpreter_args
    return struct(**data)

def _rlocationpath(file, workspace_name):
    if file.short_path.startswith("../"):
        return file.short_path[len("../"):]

    return "{}/{}".format(workspace_name, file.short_path)

def create_python_startup_args(*, ctx, version_info):
    """Construct an Args object for running python scripts.

    A python script can be added to the resulting Args object to spawn
    a process for it.

    Args:
        ctx (ctx): The rule's context object.
        version_info (struct): Python version info from `py_toolchain`.

    Returns:
        Args: An args object.
    """
    python_args = ctx.actions.args()
    python_args.add("-B")  # don't write .pyc files on import; also PYTHONDONTWRITEBYTECODE=x
    python_args.add("-s")  # don't add user site directory to sys.path; also PYTHONNOUSERSITE

    if (version_info.major >= 3 and version_info.minor >= 11) or version_info.major > 3:
        python_args.add("-P")  # safe paths (available in Python 3.11)

    return python_args

def zip_resource_set(_os_name, inputs):
    """A `ctx.actions.run.resource_set` function intended for python zipfile actions.

    Args:
        _os_name (str): The name of the exec operating system.
        inputs (int): The number if inputs to the action

    Returns:
        dict: A mapping of resource name to their desired values.
    """
    return {
        # A somewhat arbitrary value but chosen to handle a 1GB zip
        # with 37000 files in it. Some of which are C extensions
        # some are simple python files. Note that the value is in MB.
        "memory": 0.055 * inputs,
    }

def _create_runfiles_manifest_args(*, ctx, runfiles, exclude_files = depset(), static_repos = None):
    """Create `Args` which render to a json manifest of runfiles.

    The manifest is a map of the path of each file to its path within runfiles.

    Paths are read from `File.path` in a `map_each` callback. When the `Args`
    are used as a params file of an action which supports path mapping, the
    paths in the manifest are therefore the ones that action is able to see.

    Args:
        ctx (ctx): The rule's context object.
        runfiles (Runfiles): The runfiles to list.
        exclude_files (depset): Files to leave out despite them appearing in `runfiles`.
        static_repos (list, optional): Names of repos whose files should be left out.

    Returns:
        Args: Arguments in the `multiline` format which render to the manifest.
    """
    static_repo_set = {repo: None for repo in (static_repos or [])}
    exclude_files_set = {file: None for file in exclude_files.to_list()}
    workspace_name = ctx.workspace_name

    def _manifest_entry_map(file):
        if file in exclude_files_set:
            return None
        if static_repo_set:
            repo = file.owner.workspace_name if file.owner.workspace_name else workspace_name
            if repo in static_repo_set:
                return None
        return "    {}: {}".format(
            json.encode(file.path),
            json.encode(_rlocationpath(file, workspace_name)),
        )

    manifest = ctx.actions.args()
    manifest.set_param_file_format("multiline")
    manifest.add_joined(
        runfiles.files,
        join_with = ",\n",
        format_joined = "{\n%s\n}",
        map_each = _manifest_entry_map,
        allow_closure = True,
        expand_directories = False,
        omit_if_empty = False,
    )

    return manifest

def _create_runfiles_collection(*, ctx, venv_toolchain, py_toolchain, runfiles, exclude_files = depset(), name = None, use_zip = False, static_repos = None):
    """Generate a runfiles directory

    This functionality exists due to the lack of native support for generating
    runfiles in an action. For details see: https://github.com/bazelbuild/bazel/issues/15486

    Args:
        ctx (ctx): The rule's context object.
        venv_toolchain (ToolchainInfo): A `py_venv_toolchain` toolchain.
        py_toolchain (ToolchainInfo): A `py_toolchain` toolchain for the execution platform. The
            collection is rendered by a build time action, so this must not be the target
            platform's toolchain.
        runfiles (Runfiles): The runfiles to render into a directory
        exclude_files (depset): A collection of files to exclude from the collection despite them appearing
            in `runfiles`.
        name (str, optional): An alternate name to use in the output instead of `ctx.label.name`.
        use_zip (bool, optional): If True, a zip file will be generated instead of a json manifest.
        static_repos (list, optional): A list of repo names whose files should be excluded from
            the collection. These repos contain only source files and will be referenced
            in-place on disk at runtime.

    Returns:
        Tuple[File, Runfiles]: The generated runfiles collection and associated runfiles.
    """

    py_runtime = py_toolchain.py3_runtime
    interpreter = None
    if py_runtime.interpreter:
        interpreter = py_runtime.interpreter

    if not interpreter:
        fail("Unable to locate interpreter from py_toolchain: {}".format(py_toolchain))

    if name == None:
        name = ctx.label.name

    static_repo_set = {repo: None for repo in (static_repos or [])}

    if use_zip:
        output = ctx.actions.declare_file("{}.venv_runfiles.zip".format(name))
        resource_set = zip_resource_set

        if static_repo_set:
            workspace_name_for_filter = ctx.workspace_name
            inputs = depset([
                file
                for file in runfiles.files.to_list()
                if (file.owner.workspace_name or workspace_name_for_filter) not in static_repo_set
            ])
        else:
            inputs = runfiles.files

        # When creating zips, the zip should be the only runfile required.
        output_runfiles = ctx.runfiles()
    else:
        output = ctx.actions.declare_file("{}.venv_runfiles.json".format(name))
        resource_set = None
        inputs = depset()

        # When creating json manifests, all other runfiles will be required.
        output_runfiles = runfiles

    exclude_files_set = {file: None for file in exclude_files.to_list()}

    workspace_name = ctx.workspace_name

    def _is_excluded(file):
        if file in exclude_files_set:
            return True
        if static_repo_set:
            repo = file.owner.workspace_name if file.owner.workspace_name else workspace_name
            if repo in static_repo_set:
                return True
        return False

    if not use_zip:
        # A manifest is only a reformatting of data known at analysis time, so
        # it's written directly instead of spawning an interpreter for it.
        ctx.actions.write(
            output = output,
            content = _create_runfiles_manifest_args(
                ctx = ctx,
                runfiles = runfiles,
                exclude_files = exclude_files,
                static_repos = static_repos,
            ),
        )

        return output, output_runfiles

    python_args = create_python_startup_args(ctx = ctx, version_info = py_runtime.interpreter_version_info)

    python_args.add(venv_toolchain.runfiles_maker)

    python_args.add("--output", output)

    runfiles_args = ctx.actions.args()
    runfiles_args.use_param_file("@%s", use_always = True)

    def _runfiles_filter_map(file):
        if _is_excluded(file):
            return None
        return "{}={}".format(file.path, _rlocationpath(file, workspace_name))

    runfiles_args.add_all(
        runfiles.files,
        map_each = _runfiles_filter_map,
        allow_closure = True,
        expand_directories = False,
    )

    ctx.actions.run(
        mnemonic = "PyVenvRunfiles",
        executable = interpreter,
        tools = depset(
            [
                venv_toolchain.runfiles_maker,
            ],
            transitive = [
                py_runtime.files,
            ],
        ),
        outputs = [output],
        inputs = inputs,
        arguments = [python_args, runfiles_args],
        env = ctx.configuration.default_shell_env,
        resource_set = resource_set,
        toolchain = None,
    )

    return output, output_runfiles

def _create_venv_entrypoint(
        *,
        ctx,
        venv_toolchain,
        py_info,
        main,
        runfiles,
        py_toolchain = None,
        name = None,
        use_source_deps_in_place = None,
        interpreter_args = None):
    """Create an executable which constructs a python venv and subprocesses a given entrypoint.

    The executable locates everything it needs in runfiles so is for use as the
    executable of a target (e.g. `bazel run` and `bazel test`). To run a venv in an action see
    [`py_venv_common.create_venv_action`](#py_venv_commoncreate_venv_action).

    Args:
        ctx (ctx): The rule's context object.
        venv_toolchain (ToolchainInfo): A `py_venv_toolchain` toolchain.
        py_info (PyInfo): The `PyInfo` provider for the current target.
        main (File): The main python entrypoint.
        runfiles (Runfiles): Runfiles associated with the executable.
        py_toolchain (ToolchainInfo, optional): A `py_toolchain` toolchain. If one is not
            provided one will be acquired via `py_venv_toolchain`.
        name (str, optional): An alternate name to use in the output instead of `ctx.label.name`.
        use_source_deps_in_place (bool, optional): Overrides
            `--@rules_venv//python/venv/settings:experimental_windows_use_source_deps_in_place`
            for this venv. The default of `None` follows the setting. `False` renders every
            file the venv uses into the runfiles tree instead of referencing it where Bazel
            already put it, which a caller needs when the venv's contents are read by path and
            those paths have to hold outside this machine: a file referenced in place is named
            through the execution root, and so through the user's checkout and sandbox.
        interpreter_args (list, optional): Arguments for the venv's interpreter, placed
            before `main`.

    Returns:
        Tuple[File, Runfiles]: The generated entrypoint and associated runfiles.
    """
    if py_toolchain == None:
        py_toolchain = venv_toolchain.py_toolchain

    workspace_name = ctx.workspace_name

    py_runtime = py_toolchain.py3_runtime
    interpreter = None
    if py_runtime.interpreter:
        interpreter = _rlocationpath(py_runtime.interpreter, workspace_name)
    else:
        interpreter = py_runtime.interpreter_path

    if not interpreter:
        fail("Unable to locate interpreter from py_toolchain: {}".format(py_toolchain))

    venv = _create_venv_inputs(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_toolchain = py_toolchain,
        py_info = py_info,
        runfiles = runfiles,
        name = name,
        use_source_deps_in_place = use_source_deps_in_place,
        render_runfiles = not venv_toolchain.runfiles_enabled,
        interpreter_args = interpreter_args,
    )
    name = venv.name

    is_windows = venv_toolchain.entrypoint.basename.endswith(".bat")
    entrypoint = ctx.actions.declare_file("{}.{}".format(name, "bat" if is_windows else "sh"))

    venv_runfiles = venv.collection_runfiles

    runfiles_path = ""
    if not venv_toolchain.runfiles_enabled:
        # The collection is rendered at build time, so the action runs with the
        # execution platform's interpreter rather than the one the venv is for.
        runfiles_collection, associated_runfiles = _create_runfiles_collection(
            ctx = ctx,
            venv_toolchain = venv_toolchain,
            py_toolchain = venv_toolchain.py_toolchain_exec,
            runfiles = venv.collection_runfiles,
            exclude_files = venv.interpreter_runfiles.files,
            name = name,
            use_zip = False,
            static_repos = venv.static_repos,
        )
        runfiles_path = _rlocationpath(runfiles_collection, workspace_name)

        # Potentially update venv runfiles.
        venv_runfiles = associated_runfiles.merge(ctx.runfiles(transitive_files = depset([runfiles_collection])))

    ctx.actions.expand_template(
        output = entrypoint,
        template = venv_toolchain.entrypoint,
        substitutions = {
            "{MAIN}": _rlocationpath(main, workspace_name),
            "{PY_RUNTIME}": interpreter,
            "{VENV_CONFIG}": _rlocationpath(venv.config, workspace_name),
            "{VENV_PROCESS_WRAPPER}": _rlocationpath(venv_toolchain.process_wrapper, workspace_name),
            "{VENV_RUNFILES_COLLECTION}": runfiles_path,
        },
        is_executable = True,
    )

    venv_runfiles = venv.interpreter_runfiles.merge(
        venv_runfiles.merge(
            ctx.runfiles(files = [
                main,
            ]),
        ),
    )

    return entrypoint, venv_runfiles

def _create_venv_inputs(
        *,
        ctx,
        venv_toolchain,
        py_toolchain,
        py_info,
        runfiles,
        name,
        use_source_deps_in_place,
        render_runfiles,
        interpreter_args = None):
    """Write the venv config and gather the files a venv is built from.

    Args:
        ctx (ctx): The rule's context object.
        venv_toolchain (ToolchainInfo): A `py_venv_toolchain` toolchain.
        py_toolchain (ToolchainInfo): A `py_toolchain` toolchain.
        py_info (PyInfo): The `PyInfo` provider for the current target.
        runfiles (Runfiles): Runfiles associated with the entrypoint.
        name (str): An alternate name to use in the output instead of `ctx.label.name`.
        use_source_deps_in_place (bool): See `_create_venv_entrypoint`.
        render_runfiles (bool): Whether the venv renders its own runfiles
            instead of using a runfiles directory from Bazel.
        interpreter_args (list, optional): See `_create_venv_entrypoint`.

    Returns:
        struct: A struct with the following fields:
            - name (str): The name outputs are declared with.
            - config (File): The venv config.
            - collection_runfiles (Runfiles): The files the venv is built from.
            - interpreter_runfiles (Runfiles): The files needed to start the venv.
            - static_repos (list[str]|None): Repos to reference in place.
    """
    workspace_name = ctx.workspace_name
    py_runtime = py_toolchain.py3_runtime

    if name == None:
        name = ctx.label.name

    if use_source_deps_in_place == None:
        use_source_deps_in_place = venv_toolchain._experimental_windows_use_source_deps_in_place

    collection_runfiles = ctx.runfiles(transitive_files = depset(transitive = [
        py_info.transitive_sources,
    ])).merge(runfiles)

    static_repos = None
    if render_runfiles:
        if use_source_deps_in_place:
            repos_with_generated = {}
            all_repos = {}
            repos_requiring_colocated_runfiles_root = {}
            for file in collection_runfiles.files.to_list():
                repo = file.owner.workspace_name if file.owner.workspace_name else workspace_name
                all_repos[repo] = True
                if not file.is_source:
                    repos_with_generated[repo] = True

                # `rules_python` runfiles infers the runfiles root from the path
                # of its own module file. If that repo is imported from the
                # source checkout while the main workspace is imported from the
                # rendered runfiles tree, repository inference breaks.
                if file.short_path.endswith("python/runfiles/runfiles.py"):
                    repos_requiring_colocated_runfiles_root[repo] = True

            # Only external repositories are safe to reference in-place.
            # The main workspace must stay inside the rendered runfiles tree so
            # repository-aware helpers like `rules_python` runfiles can infer the
            # caller's repository from a single consistent runfiles root.
            static_repos = sorted([
                r
                for r in all_repos
                if r != workspace_name and
                   r not in repos_with_generated and
                   r not in repos_requiring_colocated_runfiles_root
            ])

    venv_config_info = create_venv_config_info(
        label = ctx.label,
        name = name.replace("/", "_"),
        imports = py_info.imports.to_list(),
        static_repos = static_repos,
        interpreter_args = interpreter_args,
    )

    venv_config = ctx.actions.declare_file("{}.venv_config.json".format(name))
    ctx.actions.write(
        output = venv_config,
        content = json.encode_indent(
            venv_config_info,
            indent = " " * 4,
        ),
    )

    interpreter_runfiles = ctx.runfiles(transitive_files = depset(transitive = [
        depset([
            venv_toolchain.process_wrapper,
            venv_config,
        ]),
        py_runtime.files,
    ]))

    return struct(
        name = name,
        config = venv_config,
        collection_runfiles = collection_runfiles,
        interpreter_runfiles = interpreter_runfiles,
        static_repos = static_repos,
    )

def _create_venv_action(
        *,
        ctx,
        venv_toolchain,
        py_info,
        main,
        runfiles,
        py_toolchain = None,
        name = None,
        use_source_deps_in_place = None):
    """Create what's needed to run a given entrypoint in a python venv within an action.

    Actions have no runfiles directory so the venv renders its own from the files
    it's given. The action runs the interpreter directly and no paths are written
    into any file it reads. The paths of the venv config, the entrypoint and every
    runfile are instead passed as arguments, which Bazel is able to rewrite when path
    mapping is enabled (`--experimental_output_paths=strip`).

    The returned `arguments` must be the first arguments of the action:

    ```python
    venv = py_venv_common.create_venv_action(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_info = py_info,
        main = main,
        runfiles = dep_info.runfiles,
    )

    args = ctx.actions.args()
    args.add("--output", output)

    ctx.actions.run(
        executable = venv.executable,
        arguments = venv.arguments + [args],
        tools = venv.tools,
        outputs = [output],
        execution_requirements = {"supports-path-mapping": "1"},
        toolchain = None,
    )
    ```

    Note that `supports-path-mapping` additionally requires every other path the action
    is given to be passed in a way Bazel can rewrite: as a `File` added to `Args` or read
    from `File.path` within a `map_each` callback.

    Args:
        ctx (ctx): The rule's context object.
        venv_toolchain (ToolchainInfo): A `py_venv_toolchain` toolchain.
        py_info (PyInfo): The `PyInfo` provider for the current target.
        main (File): The main python entrypoint.
        runfiles (Runfiles): Runfiles associated with the entrypoint.
        py_toolchain (ToolchainInfo, optional): A `py_toolchain` toolchain. If one is not
            provided one will be acquired via `py_venv_toolchain`.
        name (str, optional): An alternate name to use in the output instead of `ctx.label.name`.
        use_source_deps_in_place (bool, optional): See
            [`py_venv_common.create_venv_entrypoint`](#py_venv_commoncreate_venv_entrypoint).

    Returns:
        struct: A struct with the following fields:
            - executable (File|str): The interpreter to run the action with.
            - arguments (list[Args]): Arguments which must come before any others.
            - tools (depset[File]): Everything the venv needs to run.
    """
    if py_toolchain == None:
        py_toolchain = venv_toolchain.py_toolchain

    venv = _create_venv_inputs(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_toolchain = py_toolchain,
        py_info = py_info,
        runfiles = runfiles,
        name = name,
        use_source_deps_in_place = use_source_deps_in_place,
        render_runfiles = True,
    )

    py_runtime = py_toolchain.py3_runtime
    executable = py_runtime.interpreter if py_runtime.interpreter else py_runtime.interpreter_path
    if not executable:
        fail("Unable to locate interpreter from py_toolchain: {}".format(py_toolchain))

    wrapper_args = ctx.actions.args()
    wrapper_args.add(venv_toolchain.process_wrapper)

    # The runfiles manifest is a params file of the action which uses it,
    # and not the output of some other action, so its paths are rewritten
    # along with the rest of the command line.
    manifest_args = _create_runfiles_manifest_args(
        ctx = ctx,
        runfiles = venv.collection_runfiles,
        exclude_files = venv.interpreter_runfiles.files,
        static_repos = venv.static_repos,
    )
    manifest_args.use_param_file("--runfiles_manifest=%s", use_always = True)

    main_args = ctx.actions.args()
    main_args.add(venv.config)
    main_args.add(main)

    return struct(
        executable = executable,
        arguments = [wrapper_args, manifest_args, main_args],
        tools = depset([main], transitive = [
            venv.interpreter_runfiles.files,
            venv.collection_runfiles.files,
        ]),
    )

def _create_py_executable_info(
        *,
        ctx,
        venv_toolchain,
        py_info,
        main,
        runfiles,
        py_toolchain = None):
    """Create a `PyExecutableInfo` provider matching the one `rules_python` executables return.

    This lets consumers written against `rules_python` (`py_binary`, `py_test`) accept
    `rules_venv` executables interchangeably.

    Args:
        ctx (ctx): The rule's context object.
        venv_toolchain (ToolchainInfo): A `py_venv_toolchain` toolchain.
        py_info (PyInfo): The `PyInfo` provider for the current target.
        main (File): The main python entrypoint.
        runfiles (Runfiles): Runfiles associated with the executable, excluding anything
            generated by `create_venv_entrypoint`.
        py_toolchain (ToolchainInfo, optional): A `py_toolchain` toolchain. If one is not
            provided one will be acquired via `py_venv_toolchain`.

    Returns:
        PyExecutableInfo: The provider.
    """
    if py_toolchain == None:
        py_toolchain = venv_toolchain.py_toolchain

    py_runtime = py_toolchain.py3_runtime

    # Mirror `rules_python`: an absolute path for platform runtimes, otherwise a
    # runfiles-relative path to an interpreter found within `runfiles_without_exe`.
    if py_runtime.interpreter_path:
        interpreter_path = py_runtime.interpreter_path
    elif py_runtime.interpreter:
        interpreter_path = _rlocationpath(py_runtime.interpreter, ctx.workspace_name)
    else:
        fail("Unable to locate interpreter from py_toolchain: {}".format(py_toolchain))

    # Everything the program needs that is not specific to the generated entrypoint:
    # no entrypoint script, venv config, process wrapper, or rendered runfiles collection.
    runfiles_without_exe = ctx.runfiles(
        files = [main],
        transitive_files = depset(transitive = [
            py_info.transitive_sources,
            py_runtime.files,
        ]),
    ).merge(runfiles)

    return PyExecutableInfo(
        build_data_file = None,
        interpreter_path = interpreter_path,
        main = main,
        runfiles_without_exe = runfiles_without_exe,
    )

def _create_venv_attrs():
    """Create attributes for consumers of `py_venv_common`.

    Returns:
        dict: Attributes unique to `rules_venv` rules.
    """
    return {
        "_py_venv_toolchain": attr.label(
            doc = "A py_venv_toolchain in the exec configuration.",
            cfg = "exec",
            default = Label("//python/venv:current_py_venv_toolchain"),
        ),
    }

def _get_py_venv_toolchain(ctx, *, cfg = "target"):
    """Access the `py_venv_toolchain` from the current configuration.

    Note that for `cfg = "exec"` toolchains, the rule must have the attributes from
    [`py_venv_common.create_venv_attrs`](#py_venv_commoncreate_venv_attrs).

    Args:
        ctx (ctx): The rule's context object.
        cfg (str, optional): What configuration to access the toolchain from (`exec` or `target`).

    Returns:
        py_venv_toolchain: The accessed toolchain.
    """
    if cfg == "target":
        return ctx.toolchains[_TOOLCHAIN_TYPE]
    if cfg == "exec":
        if not hasattr(ctx.attr, "_py_venv_toolchain"):
            fail("`py_venv_common.get_py_venv_toolchain` requires that the rule for `{}` has attributes from `py_venv_common.create_venv_attrs`.".format(
                ctx.label,
            ))
        toolchain = ctx.attr._py_venv_toolchain[platform_common.ToolchainInfo]
        return toolchain
    fail("Unexpected configuration for {}: `cfg = {}`".format(
        ctx.label,
        cfg,
    ))

py_venv_common = struct(
    create_dep_info = _create_dep_info,
    create_py_info = _create_py_info,
    create_py_executable_info = _create_py_executable_info,
    create_runfiles_collection = _create_runfiles_collection,
    create_venv_action = _create_venv_action,
    create_venv_attrs = _create_venv_attrs,
    create_venv_config_info = create_venv_config_info,
    create_venv_entrypoint = _create_venv_entrypoint,
    get_toolchain = _get_py_venv_toolchain,
    TOOLCHAIN_TYPE = _TOOLCHAIN_TYPE,
)
