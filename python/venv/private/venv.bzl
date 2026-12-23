"""Bazel rules for Python venvs"""

load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//python:py_executable_info.bzl", "PyExecutableInfo")
load("//python:py_info.bzl", "PyInfo")
load("//python/private:coverage.bzl", "COVERAGE_ATTRS")
load(":venv_common.bzl", venv_common = "py_venv_common")

# Attributes `rules_python` has that do nothing here. They exist so a target
# can move between the two rule sets by changing only its `load` statement.
_UNUSED_DOC = "Accepted for compatibility with `rules_python`. It has no effect."

_COMMON_ATTRS = {
    "data": attr.label_list(
        doc = "Files needed by this rule at runtime. May list file or rule targets. Generally allows any target.",
        allow_files = True,
    ),
    "deps": attr.label_list(
        doc = "Other python targets to link to the current target.",
        providers = [[PyInfo], [CcInfo]],
    ),
    "distribs": attr.string_list(
        doc = _UNUSED_DOC,
    ),
    "imports": attr.string_list(
        doc = "List of import directories to be added to the `PYTHONPATH`.",
    ),
    "precompile": attr.string(
        doc = _UNUSED_DOC,
        default = "inherit",
        values = ["disabled", "enabled", "inherit"],
    ),
    "precompile_invalidation_mode": attr.string(
        doc = _UNUSED_DOC,
        default = "auto",
        values = ["auto", "checked_hash", "unchecked_hash"],
    ),
    "precompile_optimize_level": attr.int(
        doc = _UNUSED_DOC,
        default = 0,
    ),
    "precompile_source_retention": attr.string(
        doc = _UNUSED_DOC,
        default = "inherit",
        values = ["inherit", "keep_source", "omit_source"],
    ),
    "pyi_deps": attr.label_list(
        doc = (
            "Dependencies providing type definitions the target needs. These are only " +
            "used for type checking and are not available at runtime."
        ),
        providers = [[PyInfo], [CcInfo]],
    ),
    "pyi_srcs": attr.label_list(
        doc = (
            "Type definition files (typically `.pyi`) for the target. These are only " +
            "used for type checking and are not available at runtime."
        ),
        allow_files = True,
    ),
    "srcs": attr.label_list(
        doc = "The list of source (.py) files that are processed to create the target.",
        allow_files = [".py", ".py3"],
    ),
    "srcs_version": attr.string(
        doc = _UNUSED_DOC,
    ),
}

_LIBRARY_ATTRS = _COMMON_ATTRS | {
    "experimental_venvs_site_packages": attr.label(
        doc = _UNUSED_DOC,
    ),
    "namespace_package_files": attr.label_list(
        doc = _UNUSED_DOC,
        allow_files = True,
    ),
}

def _py_library_impl(ctx):
    dep_info = venv_common.create_dep_info(
        ctx = ctx,
        deps = ctx.attr.deps,
    )

    runfiles = ctx.runfiles(
        files = ctx.files.srcs + ctx.files.data,
    ).merge_all(
        [
            dep_info.runfiles,
        ] + [
            target[DefaultInfo].default_runfiles
            for target in ctx.attr.data
        ],
    )

    return [
        DefaultInfo(
            files = depset(ctx.files.srcs),
            runfiles = runfiles,
        ),
        venv_common.create_py_info(
            ctx = ctx,
            imports = ctx.attr.imports,
            srcs = ctx.files.srcs,
            dep_info = dep_info,
            pyi_srcs = ctx.files.pyi_srcs,
            pyi_deps = ctx.attr.pyi_deps,
        ),
        coverage_common.instrumented_files_info(
            ctx,
            dependency_attributes = ["deps"],
            extensions = ["py"],
            source_attributes = ["srcs"],
        ),
    ]

py_library = rule(
    doc = """\
A library of Python code that can be depended upon.
""",
    implementation = _py_library_impl,
    attrs = _LIBRARY_ATTRS,
    provides = [PyInfo],
)

def _create_run_environment_info(ctx, env, env_inherit, targets):
    """Create an environment info provider

    This macro performs location expansions.

    Args:
        ctx (ctx): The rule's context object.
        env (dict): Environment variables to set.
        env_inherit (list): Environment variables to inehrit from the host.
        targets (List[Target]): Targets to use in location expansion.

    Returns:
        RunEnvironmentInfo: The provider.
    """

    known_variables = {}
    for target in ctx.attr.toolchains:
        if platform_common.TemplateVariableInfo in target:
            variables = getattr(target[platform_common.TemplateVariableInfo], "variables", {})
            known_variables.update(variables)

    expanded_env = {}
    for key, value in env.items():
        expanded_env[key] = ctx.expand_make_variables(
            key,
            ctx.expand_location(value, targets),
            known_variables,
        )

    workspace_name = ctx.label.workspace_name
    if not workspace_name:
        workspace_name = ctx.workspace_name

    if not workspace_name:
        workspace_name = "_main"

    # Needed for bzlmod-aware runfiles resolution.
    expanded_env["REPOSITORY_NAME"] = workspace_name

    return RunEnvironmentInfo(
        environment = expanded_env,
        inherited_environment = env_inherit,
    )

def compute_main(label, srcs, main = None):
    """Determine the main entrypoint for executable rules.

    Args:
        label (label): The label of the srcs owner.
        srcs (list): A list of File objects.
        main (File, optional): An explicit contender for the main entrypoint.

    Returns:
        File: The file to use for the main entrypoint.
    """
    if main:
        if main not in srcs:
            fail("`main` was not found in `srcs`. Please add `{}` to `srcs` for {}".format(
                main.path,
                label,
            ))
        return main

    if len(srcs) == 1:
        main = srcs[0]
    else:
        candidates = []
        for src in srcs:
            if not src.basename.endswith(".py"):
                continue
            basename = src.basename[:-len(".py")]
            if basename == label.name:
                candidates.append(src)

        if len(candidates) > 1:
            fail("Multiple files match candidates for `main` ({}). Please explicitly specify which to use for {}".format(
                ", ".join([src.short_path for src in candidates]),
                label,
            ))

        if candidates:
            main = candidates[0]

    if not main:
        if srcs:
            fail("No file in `srcs` matches `{}.py`. Please explicitly specify `main` for {}".format(
                label.name,
                label,
            ))
        fail("`main` and no `srcs` were specified. Please update {}".format(
            label,
        ))

    return main

_MAIN_MODULE_TEMPLATE = """\
\"\"\"The entrypoint of `{label}`, which runs the module named by `main_module`.\"\"\"

import runpy

runpy.run_module({module}, run_name="__main__", alter_sys=True)
"""

def _compute_executable_main(ctx):
    """Determine the main entrypoint from the attributes of an executable rule.

    Args:
        ctx (ctx): The rule's context object.

    Returns:
        File: The file to use for the main entrypoint.
    """
    unsupported = [
        str(setting.label)
        for setting in ctx.attr.config_settings
        if setting.label != _PYTHON_VERSION_FLAG
    ]
    if unsupported:
        fail("`config_settings` of {} can only set `{}`. Unsupported settings: {}".format(
            ctx.label,
            _PYTHON_VERSION_FLAG,
            ", ".join(unsupported),
        ))

    if not ctx.attr.main_module:
        return compute_main(
            label = ctx.label,
            main = ctx.file.main,
            srcs = ctx.files.srcs,
        )

    if ctx.attr.main:
        fail("Only one of `main` and `main_module` can be set for {}".format(ctx.label))

    # The entrypoint is always a file, so the module is run by one that is
    # generated for it. This is what `python -m` does.
    main = ctx.actions.declare_file("{}.main_module.py".format(ctx.label.name))
    ctx.actions.write(
        output = main,
        content = _MAIN_MODULE_TEMPLATE.format(
            label = ctx.label,
            module = repr(ctx.attr.main_module),
        ),
    )
    return main

_PYTHON_VERSION_FLAG = Label("@rules_python//python/config_settings:python_version")

def _executable_transition_impl(settings, attr):
    flag = str(_PYTHON_VERSION_FLAG)
    python_version = settings[flag]

    for setting, value in attr.config_settings.items():
        if setting == _PYTHON_VERSION_FLAG and value != "INHERIT":
            python_version = value

    # `PY2` and `PY3` are what the attribute held before it took a version.
    if attr.python_version and attr.python_version not in ("PY2", "PY3"):
        python_version = attr.python_version

    return {flag: python_version}

_executable_transition = transition(
    implementation = _executable_transition_impl,
    inputs = [str(_PYTHON_VERSION_FLAG)],
    outputs = [str(_PYTHON_VERSION_FLAG)],
)

def _create_compat_symlink(ctx, executable):
    """Create an extensionless alias of an executable's entrypoint.

    `rules_python` names its executables `<name>`, so tooling that locates
    `bazel-bin/<package>/<name>` expects that file to exist. The entrypoint
    itself keeps its `.sh` suffix; the alias is a symlink and is only created
    on platforms where the entrypoint is a shell script, as Windows cannot
    be relied on for symlink support.

    Args:
        ctx (ctx): The rule's context object.
        executable (File): The entrypoint produced by `create_venv_entrypoint`.

    Returns:
        list: The symlink, or an empty list when none was created.
    """
    if executable.extension != "sh":
        return []

    symlink = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(
        output = symlink,
        target_file = executable,
        is_executable = True,
    )
    return [symlink]

def _py_binary_impl(ctx):
    venv_toolchain = ctx.toolchains[venv_common.TOOLCHAIN_TYPE]

    dep_info = venv_common.create_dep_info(
        ctx = ctx,
        deps = ctx.attr.deps,
    )

    py_info = venv_common.create_py_info(
        ctx = ctx,
        imports = ctx.attr.imports,
        srcs = ctx.files.srcs,
        dep_info = dep_info,
        pyi_srcs = ctx.files.pyi_srcs,
        pyi_deps = ctx.attr.pyi_deps,
    )

    direct_runfiles = ctx.runfiles(files = ctx.files.srcs + ctx.files.data).merge_all(
        [
            dep_info.runfiles,
        ] + [
            target[DefaultInfo].default_runfiles
            for target in ctx.attr.data
        ],
    )

    main = _compute_executable_main(ctx)

    executable, runfiles = venv_common.create_venv_entrypoint(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_info = py_info,
        main = main,
        runfiles = direct_runfiles,
        interpreter_args = ctx.attr.interpreter_args,
    )

    py_executable_info = venv_common.create_py_executable_info(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_info = py_info,
        main = main,
        runfiles = direct_runfiles,
    )

    return [
        DefaultInfo(
            files = depset([executable] + _create_compat_symlink(ctx, executable) + ctx.files.srcs + ctx.files.data),
            runfiles = runfiles,
            executable = executable,
        ),
        py_info,
        py_executable_info,
        coverage_common.instrumented_files_info(
            ctx,
            dependency_attributes = ["deps"],
            extensions = ["py"],
            source_attributes = ["srcs"],
        ),
        _create_run_environment_info(
            ctx = ctx,
            env = ctx.attr.env,
            env_inherit = [],
            targets = ctx.attr.data,
        ),
    ]

_EXECUTABLE_ATTRS = _COMMON_ATTRS | {
    "config_settings": attr.label_keyed_string_dict(
        doc = (
            "Build settings to change for this target and its dependencies. Only " +
            "`@rules_python//python/config_settings:python_version` can be set. The " +
            "value `INHERIT` leaves a setting as it is."
        ),
    ),
    "env": attr.string_dict(
        doc = "Dictionary of strings; values are subject to `$(location)` and \"Make variable\" substitution.",
    ),
    "interpreter_args": attr.string_list(
        doc = "Arguments that are only applicable to the interpreter, placed before the entrypoint.",
    ),
    "legacy_create_init": attr.int(
        doc = _UNUSED_DOC,
        default = -1,
        values = [-1, 0, 1],
    ),
    "main": attr.label(
        doc = (
            "The name of the source file that is the main entry point of the application. " +
            "This file must also be listed in `srcs`. If left unspecified, `name` is used " +
            "instead. If `name` does not match any filename in `srcs`, `main` must be specified. " +
            "This is mutually exclusive with `main_module`."
        ),
        allow_single_file = True,
    ),
    "main_module": attr.string(
        doc = (
            "The module name to execute as the main program, as `python -m` would. " +
            "This is mutually exclusive with `main`."
        ),
    ),
    "pyc_collection": attr.string(
        doc = _UNUSED_DOC,
        default = "inherit",
        values = ["disabled", "include_pyc", "inherit"],
    ),
    "python_version": attr.string(
        doc = (
            "The Python version this target should use, e.g. `3.11`. It is applied by " +
            "setting `@rules_python//python/config_settings:python_version` for this " +
            "target and its dependencies. If unspecified the incoming configuration is used."
        ),
    ),
}

def _stamp_attr(default):
    return attr.int(
        doc = _UNUSED_DOC,
        default = default,
        values = [-1, 0, 1],
    )

py_binary = rule(
    doc = """\
A `py_binary` is an executable Python program consisting of a collection of
`.py` source files (possibly belonging to other `py_library` rules), a `*.runfiles`
directory tree containing all the code and data needed by the program at run-time,
and a stub script that starts up the program with the correct initial environment
and data.

```python
load("@rules_venv//python/venv:defs.bzl", "py_binary")

py_binary(
    name = "foo",
    srcs = ["foo.py"],
    data = [":transform"],  # a cc_binary which we invoke at run time
    deps = [
        ":bar",  # a py_library
    ],
)
```
""",
    implementation = _py_binary_impl,
    attrs = _EXECUTABLE_ATTRS | {
        "stamp": _stamp_attr(-1),
    },
    cfg = _executable_transition,
    provides = [PyInfo, PyExecutableInfo],
    toolchains = [venv_common.TOOLCHAIN_TYPE],
    executable = True,
)

def _py_test_impl(ctx):
    venv_toolchain = ctx.toolchains[venv_common.TOOLCHAIN_TYPE]
    py_toolchain = venv_toolchain.py_toolchain

    dep_info = venv_common.create_dep_info(
        ctx = ctx,
        deps = ctx.attr.deps,
    )

    py_info = venv_common.create_py_info(
        ctx = ctx,
        imports = ctx.attr.imports,
        srcs = ctx.files.srcs,
        dep_info = dep_info,
        pyi_srcs = ctx.files.pyi_srcs,
        pyi_deps = ctx.attr.pyi_deps,
    )

    direct_runfiles = ctx.runfiles(files = ctx.files.srcs + ctx.files.data).merge_all(
        [
            dep_info.runfiles,
        ] + [
            target[DefaultInfo].default_runfiles
            for target in ctx.attr.data
        ],
    )

    main = _compute_executable_main(ctx)

    executable, runfiles = venv_common.create_venv_entrypoint(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_info = py_info,
        main = main,
        runfiles = direct_runfiles,
        interpreter_args = ctx.attr.interpreter_args,
    )

    py_executable_info = venv_common.create_py_executable_info(
        ctx = ctx,
        venv_toolchain = venv_toolchain,
        py_info = py_info,
        main = main,
        runfiles = direct_runfiles,
    )

    coverage_files_direct = []
    coverage_files_transitive = []
    if ctx.configuration.coverage_enabled:
        py_runtime = py_toolchain.py3_runtime
        if py_runtime.coverage_tool:
            coverage_files_direct.append(py_runtime.coverage_tool)
        if py_runtime.coverage_files:
            coverage_files_transitive.append(py_runtime.coverage_files)

    return [
        DefaultInfo(
            files = depset([executable] + _create_compat_symlink(ctx, executable) + ctx.files.srcs + ctx.files.data),
            runfiles = runfiles,
            executable = executable,
        ),
        py_info,
        py_executable_info,
        coverage_common.instrumented_files_info(
            ctx,
            dependency_attributes = ["deps"],
            extensions = ["py"],
            source_attributes = ["srcs"],
        ),
        _create_run_environment_info(
            ctx = ctx,
            env = ctx.attr.env,
            env_inherit = ctx.attr.env_inherit,
            targets = ctx.attr.data,
        ),
    ]

py_test = rule(
    doc = """\
A `py_test` rule compiles a test. A test is a binary wrapper around some test code.
""",
    implementation = _py_test_impl,
    attrs = _EXECUTABLE_ATTRS | COVERAGE_ATTRS | {
        "env_inherit": attr.string_list(
            doc = "Specifies additional environment variables to inherit from the external environment when the test is executed by `bazel test`.",
        ),
        "stamp": _stamp_attr(0),
    },
    cfg = _executable_transition,
    provides = [PyInfo, PyExecutableInfo],
    toolchains = [venv_common.TOOLCHAIN_TYPE],
    test = True,
)
