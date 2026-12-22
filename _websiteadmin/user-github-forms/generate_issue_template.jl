#!/usr/bin/env julia

using YAML
using CSV
using DataFrames

const VOCAB_PATH = "_websiteadmin/config/taskview.fields.yaml"
const GRAPHTYPE_CSV_PATH = "_websiteadmin/config/graphtype_keywords.csv"
const OUTPUT_PATH = ".github/ISSUE_TEMPLATE/software.yml"

struct VocabField
    field::String
    description::String
    task_view_heading::Union{String, Nothing}
    children::Vector{VocabField}
    aliases::Vector{String}
end

function parse_vocab_field(d::Dict)
    return VocabField(
        get(d, "field", ""),
        get(d, "description", ""),
        get(d, "task-view-heading", nothing),
        [parse_vocab_field(c) for c in get(d, "children", [])],
        get(d, "aliases", String[])
    )
end

function load_vocabulary(path::String)
    data = YAML.load_file(path)
    fields = [parse_vocab_field(f) for f in data["fields"]]
    return fields
end

function load_graphtype_keywords(path::String)
    df = CSV.read(path, DataFrame)
    keywords = df.keyword |> collect
    descriptions = Dict(zip(df.keyword, df.description))
    return keywords, descriptions
end

# ---------------------------------------------------------------------------
# CFF source dropdown
# ---------------------------------------------------------------------------

const CFF_DIR_DEFAULT = "packagedata"

function cff_dir()
    return get(ENV, "CFF_DIR", CFF_DIR_DEFAULT)
end

# Dropdown offered to the submitter: "Supplying a new software record" first,
# then one option per existing software record (.yaml) in CFF_DIR. Option labels
# and values are the package name stem (filename minus .yaml).
function build_cff_source_element(dir::String)
    stems = String[]
    if isdir(dir)
        for f in readdir(dir)
            if endswith(lowercase(f), ".yaml")
                push!(stems, replace(f, r"\.yaml$"i => ""))
            end
        end
    end
    sort!(stems)
    options = ["Supplying a new software record"; [s * ".jl" for s in stems]]
    return Dict(
        "type" => "dropdown",
        "id" => "cff-source",
        "attributes" => Dict(
            "label" => "Citation File (CFF) Source",
            "description" => "Select an existing software record to edit its fields, or supply a new one.",
            "options" => options
        ),
        "validations" => Dict("required" => false)
    )
end

# CFF-backed form fields whose client-side `required` is relaxed so a partial
# edit can submit blank values (the script fills them from the CFF).
const CFF_RELAX_IDS = ["software-title", "one-line-message", "url", "version", "release-date"]

function relax_required!(elems::Vector{String})
    for i in eachindex(elems)
        for fid in CFF_RELAX_IDS
            if occursin("id: $(fid)", elems[i])
                elems[i] = replace(elems[i], "required: true" => "required: false")
            end
        end
    end
    return elems
end

function collect_leaf_tasks(fields::Vector{VocabField})
    leaves = VocabField[]
    for f in fields
        if f.task_view_heading !== nothing && isempty(f.children)
            push!(leaves, f)
        end
        append!(leaves, collect_leaf_tasks(f.children))
    end
    return leaves
end

function collect_parent_tasks(fields::Vector{VocabField})
    parents = Tuple{String, String, Vector{VocabField}}[]  # (field_key, heading, children)
    for f in fields
        if f.task_view_heading !== nothing && !isempty(f.children)
            push!(parents, (f.field, f.task_view_heading, f.children))
        end
        append!(parents, collect_parent_tasks(f.children))
    end
    return parents
end

function collect_standalone_leaf_tasks(fields::Vector{VocabField})
    standalone = VocabField[]
    for f in fields
        if f.task_view_heading !== nothing && isempty(f.children) && f.field != "graphtype"
            push!(standalone, f)
        end
    end
    return standalone
end

function escape_yaml_string(s::String)
    s = replace(s, "\"" => "\\\"")
    s = replace(s, "\n" => "\\n")
    return s
end

# ---------------------------------------------------------------------------
# Dynamic body-section generators (return vectors of body-element Dicts)
# ---------------------------------------------------------------------------

function build_task_block_elements(parent_tasks, standalone_tasks)
    elements = Dict[]

    push!(elements, Dict(
        "type" => "markdown",
        "attributes" => Dict(
            "value" => "## Tasks and Subtasks\nSelect the tasks your software performs. Each section below corresponds to a task category from the Phylogenetics task view vocabulary. Enter a description for each task your software handles.\n\nLeave a text entry area blank if that task/subtask does not apply to your software."
        )
    ))

    for (parent_key, parent_heading, children) in parent_tasks
        push!(elements, Dict(
            "type" => "markdown",
            "attributes" => Dict("value" => "### $(escape_yaml_string(parent_heading))")
        ))
        for child in children
            push!(elements, Dict(
                "type" => "input",
                "id" => child.field,
                "attributes" => Dict(
                    "label" => escape_yaml_string(child.task_view_heading),
                    "placeholder" => "Enter description if this software performs this task..."
                ),
                "validations" => Dict("required" => false)
            ))
        end
    end

    for task in standalone_tasks
        push!(elements, Dict(
            "type" => "markdown",
            "attributes" => Dict("value" => "### $(escape_yaml_string(task.task_view_heading))")
        ))
        push!(elements, Dict(
            "type" => "input",
            "id" => task.field,
            "attributes" => Dict(
                "label" => escape_yaml_string(task.task_view_heading),
                "placeholder" => "Enter description if this software performs this task..."
            ),
            "validations" => Dict("required" => false)
        ))
    end

    return elements
end

function build_graph_checkbox_element(graphtype_keywords, graphtype_descriptions)
    options = Dict[]
    for kw in graphtype_keywords
        desc = get(graphtype_descriptions, kw, "")
        label = isempty(desc) ? kw : "$kw — $desc"
        push!(options, Dict("label" => escape_yaml_string(label)))
    end

    return Dict(
        "type" => "checkboxes",
        "id" => "graph-types",
        "attributes" => Dict(
            "label" => "Graph Types Handled",
            "description" => "Select all graph types the software supports from the standard vocabulary",
            "options" => options
        )
    )
end

# ---------------------------------------------------------------------------
# Serialization of a single body element Dict to YAML lines (2-space base indent)
# ---------------------------------------------------------------------------

yaml_bool(v::Bool) = v ? "true" : "false"
yaml_bool(v) = string(v)

function attr_line(k::String, v, indent::Int)
    pad = " "^indent
    if k == "value"
        return "$(pad)$(k): |\n$(pad)  $(replace(v, "\n" => "\n$(pad)  "))"
    elseif k == "options"
        lines = String["$(pad)$(k):"]
        for opt in v
            if isa(opt, AbstractDict)
                push!(lines, "$(pad)  - label: \"$(escape_yaml_string(opt["label"]))\"")
            else
                push!(lines, "$(pad)  - \"$(opt)\"")
            end
        end
        return join(lines, "\n")
    else
        return "$(pad)$(k): \"$(v)\""
    end
end

function serialize_elem(elem::Dict, base_indent::Int=2)
    lines = String[]
    pad = " "^base_indent
    push!(lines, "$(pad)- type: $(elem["type"])")
    if haskey(elem, "id")
        push!(lines, "$(pad)  id: $(elem["id"])")
    end
    if haskey(elem, "attributes")
        push!(lines, "$(pad)  attributes:")
        attrs = elem["attributes"]
        ordered_keys = ["label", "description", "placeholder", "value", "options"]
        for k in ordered_keys
            if haskey(attrs, k)
                push!(lines, attr_line(k, attrs[k], base_indent + 4))
            end
        end
        for k in keys(attrs)
            if !(k in ordered_keys)
                push!(lines, attr_line(k, attrs[k], base_indent + 4))
            end
        end
    end
    if haskey(elem, "validations")
        push!(lines, "$(pad)  validations:")
        for k in keys(elem["validations"])
            push!(lines, "$(pad)    $(k): $(yaml_bool(elem["validations"][k]))")
        end
    end
    return join(lines, "\n")
end

# ---------------------------------------------------------------------------
# String-based partial regeneration
# ---------------------------------------------------------------------------

function split_body_elements(body_str::String)
    lines = split(body_str, "\n")
    elements = String[]
    current = String[]
    for line in lines
        if occursin(r"^  - type:", line)
            if !isempty(current)
                push!(elements, join(current, "\n"))
            end
            current = [line]
        else
            push!(current, line)
        end
    end
    if !isempty(current)
        push!(elements, join(current, "\n"))
    end
    return elements
end

function find_marker(elems::Vector{String}, needle::String)
    return findfirst(e -> occursin(needle, e), elems)
end

function regenerate_body(elems::Vector{String},
                         task_block_elems::Vector{String},
                         graph_cb_elem::String)
    i_tasks_intro = find_marker(elems, "## Tasks and Subtasks")
    i_add_tasks_intro = find_marker(elems, "## Additional Tasks / Subtasks")
    i_graph_cb = find_marker(elems, "id: graph-types\n")
    i_add_graph_intro = find_marker(elems, "## Additional Graph Types")

    if i_tasks_intro === nothing || i_add_tasks_intro === nothing ||
       i_graph_cb === nothing || i_add_graph_intro === nothing
        error("Could not find required section markers in existing template")
    end

    new_elems = String[]
    # Static elements before the task block intro
    append!(new_elems, elems[1:i_tasks_intro-1])
    # Regenerated task block (intro + subsections)
    append!(new_elems, task_block_elems)
    # Static elements from Additional Tasks intro up to (but not incl.) graph checkboxes
    append!(new_elems, elems[i_add_tasks_intro:i_graph_cb-1])
    # Regenerated graph checkboxes
    push!(new_elems, graph_cb_elem)
    # Static elements from Additional Graph Types intro to end
    append!(new_elems, elems[i_add_graph_intro:end])

    return new_elems
end

function generate_issue_template()
    fields = load_vocabulary(VOCAB_PATH)
    graphtype_keywords, graphtype_descriptions = load_graphtype_keywords(GRAPHTYPE_CSV_PATH)
    parent_tasks = collect_parent_tasks(fields)
    standalone_tasks = collect_standalone_leaf_tasks(fields)

    task_block_dicts = build_task_block_elements(parent_tasks, standalone_tasks)
    task_block_elems = [serialize_elem(e) for e in task_block_dicts]
    graph_cb_elem = serialize_elem(build_graph_checkbox_element(graphtype_keywords, graphtype_descriptions))

    if !isfile(OUTPUT_PATH)
        error("Template file not found at $OUTPUT_PATH. Cannot partially regenerate without existing template.")
    end

    content = replace(read(OUTPUT_PATH, String), "\r\n" => "\n", "\r" => "\n")
    marker = "body:\n"
    idx = findfirst(marker, content)
    if idx === nothing
        error("Could not find 'body:' marker in template")
    end
    header = content[1:idx.stop]
    body_str = content[idx.stop+1:end]
    elems = split_body_elements(body_str)

    # Remove any existing CFF source dropdown so regeneration doesn't duplicate it,
    # then insert the fresh one right before the Software Title field.
    # Relax client-side `required` on CFF-backed fields so partial edits can
    # submit blank values (filled from the CFF by generate_software_yaml.jl).
    filter!(e -> !occursin("id: cff-source", e), elems)
    cff_elem = serialize_elem(build_cff_source_element(cff_dir()))
    insert_idx = findfirst(e -> occursin("id: software-title", e), elems)
    if insert_idx !== nothing
        insert!(elems, insert_idx, cff_elem)
    else
        push!(elems, cff_elem)
    end
    relax_required!(elems)

    new_elems = regenerate_body(elems, task_block_elems, graph_cb_elem)
    new_body = join(new_elems, "\n")
    mkpath(dirname(OUTPUT_PATH))
    write(OUTPUT_PATH, header * new_body)
    println("Partially regenerated $(OUTPUT_PATH)")
end

generate_issue_template()