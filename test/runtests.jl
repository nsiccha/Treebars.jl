using TestItemRunner, SelectiveTests

const _TREEBARS_NAME_PREFIX = "--name="
const _TREEBARS_TAG_PREFIX = "--tag="
const _TREEBARS_FILE_PREFIX = "--file="
const _TREEBARS_REQUESTED_TESTS = parse_item_keys(ARGS; flag="--htmxo-test")
const _TREEBARS_REQUESTED_NAMES = Set(
    arg[length(_TREEBARS_NAME_PREFIX) + 1:end]
    for arg in ARGS if startswith(arg, _TREEBARS_NAME_PREFIX)
)
const _TREEBARS_REQUESTED_TAGS = Set(Symbol(
    arg[length(_TREEBARS_TAG_PREFIX) + 1:end]
) for arg in ARGS if startswith(arg, _TREEBARS_TAG_PREFIX))
const _TREEBARS_REQUESTED_FILES = Set(replace(
    arg[length(_TREEBARS_FILE_PREFIX) + 1:end], '\\' => '/'
) for arg in ARGS if startswith(arg, _TREEBARS_FILE_PREFIX))
const _TREEBARS_LIST_ONLY = "--list" in ARGS
const _TREEBARS_PROJECT_ROOT = normpath(joinpath(@__DIR__, ".."))
const _TREEBARS_AVAILABLE_NAMES = Set{String}()
const _TREEBARS_AVAILABLE_TAGS = Set{Symbol}()
const _TREEBARS_AVAILABLE_FILES = Set{String}()
function _treebars_local_filter(item)
    file = first(split(item_key(item; root=_TREEBARS_PROJECT_ROOT), "::"; limit=2))
    push!(_TREEBARS_AVAILABLE_NAMES, item.name)
    push!(_TREEBARS_AVAILABLE_FILES, file)
    union!(_TREEBARS_AVAILABLE_TAGS, item.tags)

    (isempty(_TREEBARS_REQUESTED_NAMES) || item.name in _TREEBARS_REQUESTED_NAMES) &&
        (isempty(_TREEBARS_REQUESTED_TAGS) || !isdisjoint(_TREEBARS_REQUESTED_TAGS, item.tags)) &&
        (isempty(_TREEBARS_REQUESTED_FILES) || file in _TREEBARS_REQUESTED_FILES)
end

const _TREEBARS_SELECTION = ExactSelection(_TREEBARS_REQUESTED_TESTS;
    root=_TREEBARS_PROJECT_ROOT, filter=_treebars_local_filter)
_treebars_test_filter(item) = _TREEBARS_SELECTION(item) && !_TREEBARS_LIST_ONLY

@run_package_tests filter=_treebars_test_filter verbose=true

function _treebars_require_known(label, requested, available)
    missing = setdiff(requested, available)
    isempty(missing) || error("Unknown $label selection(s): " * join(sort!(string.(collect(missing))), ", "))
end

_treebars_require_known("name", _TREEBARS_REQUESTED_NAMES, _TREEBARS_AVAILABLE_NAMES)
_treebars_require_known("tag", _TREEBARS_REQUESTED_TAGS, _TREEBARS_AVAILABLE_TAGS)
_treebars_require_known("file", _TREEBARS_REQUESTED_FILES, _TREEBARS_AVAILABLE_FILES)
validate_selection(_TREEBARS_SELECTION; require_selected=
    !isempty(_TREEBARS_REQUESTED_TESTS) || !isempty(_TREEBARS_REQUESTED_NAMES) ||
    !isempty(_TREEBARS_REQUESTED_TAGS) || !isempty(_TREEBARS_REQUESTED_FILES))

if _TREEBARS_LIST_ONLY
    for key in sort!(collect(_TREEBARS_SELECTION.selected))
        println(key)
    end
end
