#!/usr/bin/env julia

using YAML
using CSV
using DataFrames
using Random

function escape_yaml_str(s::AbstractString)
    s_clean = replace(String(s), "\\" => "\\\\", "\"" => "\\\"", "\r\n" => " ", "\n" => " ")
    return "\"$(strip(s_clean))\""
end

function clean_field(val::AbstractString)
    v = strip(val)
    if isempty(v) || v == "_No response_" || lowercase(v) == "none"
        return ""
    end
    return String(v)
end

function parse_authors(raw::AbstractString)
    return [strip(p) for p in split(raw, r"[\n,]+") if !isempty(strip(p))]
end

function sanitize_slug(title::AbstractString)
    s = lowercase(strip(title))
    s = replace(s, r"\.jl$" => "")
    s = replace(s, r"[^a-z0-9\-]+" => "-")
    s = replace(s, r"^-+|-+$" => "")
    return isempty(s) ? "software-entry" : s
end

function output_filename(title::AbstractString)
    stem = replace(strip(title), r"\.jl$"i => "")
    stem = replace(stem, r"[^A-Za-z0-9._-]+" => "_")
    return "$(stem).yaml"
end

function write_github_env(key::AbstractString, value::AbstractString)
    env_path = get(ENV, "GITHUB_ENV", "")
    isempty(env_path) && return
    open(env_path, "a") do io
        if occursin("\n", value) || occursin("\r", value)
            delim = "GITHUB_ENV_DELIM_$(randstring(12))"
            println(io, "$(key)<<$(delim)")
            println(io, value)
            println(io, delim)
        else
            println(io, "$(key)=$(value)")
        end
    end
end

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
    return [parse_vocab_field(f) for f in data["fields"]]
end

function load_graphtype_keywords(path::String)
    df = CSV.read(path, DataFrame)
    return collect(df.keyword)
end

# ---------------------------------------------------------------------------
# CFF fallback
# ---------------------------------------------------------------------------

# Form field id -> CFF top-level key used to fill blank form fields.
const CFF_FIELD_MAP = Dict{String, String}(
    "software-title" => "title",
    "one-line-message" => "message",
    "authors"        => "authors",
    "url"            => "url",
    "version"        => "version",
    "release-date"   => "date-released",
    "uuid"           => "uuid",
    "software-type"  => "type",
    "registered"     => "registered",
    "date-updated"   => "date-updated",
    "source-url"     => "source-url",
)

function load_cff(path::String)
    cff = Dict{String, Any}()
    if isempty(path) || !isfile(path)
        return cff
    end
    try
        data = YAML.load_file(path)
        data === nothing && return cff
        for (k, v) in data
            cff[String(k)] = v
        end
    catch e
        @warn "Could not load CFF file $path: $e"
    end
    return cff
end

# Search the CFF's nested `task:` block for a leaf task field id and return its
# description string. CFF task structure:
#   task:
#     - parent_category:
#         - child_field_id: "description"
function cff_task_value(cff::Dict{String, Any}, field_id::String)
    v = get(cff, "task", nothing)
    v === nothing && return ""
    if !isa(v, AbstractVector)
        return ""
    end
    for parent_entry in v
        isa(parent_entry, AbstractDict) || continue
        for (parent_key, children) in parent_entry
            isa(children, AbstractVector) || continue
            for child_entry in children
                isa(child_entry, AbstractDict) || continue
                for (child_id, desc) in child_entry
                    if String(child_id) == field_id
                        d = desc === nothing ? "" : String(desc)
                        return strip(d)
                    end
                end
            end
        end
    end
    return ""
end

function cff_value(cff::Dict{String, Any}, key::String)
    v = get(cff, key, nothing)
    v === nothing && return ""
    if key == "authors"
        names = String[]
        for a in v
            if isa(a, AbstractDict)
                nm = get(a, "name", nothing)
                if nm === nothing
                    nm = strip(string(get(a, "given-names", "")) * " " * string(get(a, "family-names", "")))
                end
                push!(names, strip(String(nm)))
            else
                push!(names, strip(string(a)))
            end
        end
        return join(names, ", ")
    end
    return strip(string(v))
end

# ---------------------------------------------------------------------------
# Issue body parsing
# ---------------------------------------------------------------------------

# Map each rendered field label -> (field id, kind). Markdown elements have no id
# and are skipped; checkboxes are identified by their element type.
function build_label_map(template_path::String)
    label_map = Dict{String, Tuple{String, String}}()
    if !isfile(template_path)
        @warn "Issue template not found at $template_path"
        return label_map
    end
    template = YAML.load_file(template_path)
    for elem in get(template, "body", [])
        haskey(elem, "id") || continue
        label = get(get(elem, "attributes", Dict()), "label", nothing)
        label === nothing && continue
        kind = elem["type"] == "checkboxes" ? "checkboxes" : "text"
        label_map[label] = (elem["id"], kind)
    end
    return label_map
end

# Extract checked checkbox keywords from the lines of one checkbox section.
function checked_keywords(lines)
    keywords = String[]
    for line in lines
        m = match(r"^\s*-\s*\[[xX]\]\s*(.+)", line)
        m === nothing && continue
        push!(keywords, strip(split(strip(m.captures[1]), "—"; limit=2)[1]))
    end
    return join(keywords, "\n")
end

# Parse the rendered issue body into field id -> cleaned value.
#
# Headings delimit sections. Only level-3 (`###`) headings that match a known
# field label start a field section; level-2 (`##`) intros and level-3 group
# headers that are not field labels are ignored boundaries. When a label appears
# more than once (a standalone task's group header shares its label with the
# input that follows), the last non-empty section wins.
function parse_issue_body(body::String, label_map)
    # Strip a leading UTF-8 BOM if present (some editors/tools add one).
    startswith(body, "\ufeff") && (body = body[nextind(body, firstindex(body)):end])

    sections = Dict{String, Vector{Vector{String}}}()
    current_label = nothing
    current_lines = String[]

    flush_section! = function ()
        current_label === nothing || push!(get!(sections, current_label, Vector{Vector{String}}()), current_lines)
    end

    for line in split(body, "\n")
        m = match(r"^(#{2,4})\s+(.*)$", line)
        if m !== nothing
            flush_section!()
            level = length(m.captures[1])
            heading = strip(m.captures[2])
            current_label = (level == 3 && haskey(label_map, heading)) ? heading : nothing
            current_lines = String[]
        else
            current_label === nothing || push!(current_lines, line)
        end
    end
    flush_section!()

    responses = Dict{String, String}()
    for (label, blocks) in sections
        id, kind = label_map[label]
        value = ""
        for block in reverse(blocks)
            v = kind == "checkboxes" ? checked_keywords(block) : clean_field(join(block, "\n"))
            if !isempty(v)
                value = v
                break
            end
        end
        responses[id] = value
    end
    return responses
end

# ---------------------------------------------------------------------------
# Task generation (walks the vocabulary in order for deterministic output)
# ---------------------------------------------------------------------------

function is_task_field(f::VocabField)
    return f.task_view_heading !== nothing && f.field != "graphtype"
end

function build_task_blocks(fields::Vector{VocabField}, get_field)
    lines = String[]
    function emit_level(nodes, depth)
        for f in nodes
            is_task_field(f) || continue
            if isempty(f.children)
                v = get_field(f.field)
                if !isempty(v)
                    push!(lines, "  "^depth * "- $(f.field): $(escape_yaml_str(v))")
                end
            else
                child_lines = String[]
                for c in f.children
                    v = get_field(c.field)
                    if !isempty(v)
                        push!(child_lines, "  "^(depth + 1) * "- $(c.field): $(escape_yaml_str(v))")
                    end
                end
                if !isempty(child_lines)
                    push!(lines, "  "^depth * "- $(f.field):")
                    append!(lines, child_lines)
                end
            end
        end
    end
    emit_level(fields, 1)
    return lines
end

# ---------------------------------------------------------------------------
# YAML assembly helpers
# ---------------------------------------------------------------------------

function add_optional!(lines, key, value)
    isempty(value) || push!(lines, "$(key): $(escape_yaml_str(value))")
    return lines
end

function add_str_list!(lines, key, items)
    isempty(items) || begin
        push!(lines, "$(key):")
        for item in items
            push!(lines, "  - $(escape_yaml_str(item))")
        end
    end
    return lines
end

function add_name_list!(lines, key, names)
    isempty(names) || begin
        push!(lines, "$(key):")
        for name in names
            push!(lines, "  - name: $(escape_yaml_str(name))")
        end
    end
    return lines
end

# ---------------------------------------------------------------------------
# Main flow
# ---------------------------------------------------------------------------

vocab_path = get(ENV, "VOCAB_PATH", "_websiteadmin/config/taskview.fields.yaml")
graphtype_csv_path = get(ENV, "GRAPHTYPE_CSV_PATH", "_websiteadmin/config/graphtype_keywords.csv")
issue_body_file = get(ENV, "ISSUE_BODY_FILE", "")
template_path = ".github/ISSUE_TEMPLATE/software.yml"

fields = load_vocabulary(vocab_path)
graphtype_keywords = load_graphtype_keywords(graphtype_csv_path)

if isempty(issue_body_file) || !isfile(issue_body_file)
    @error "ISSUE_BODY_FILE not set or file not found"
    exit(1)
end

responses = parse_issue_body(read(issue_body_file, String), build_label_map(template_path))
get_field(id::String) = clean_field(get(responses, id, ""))

# CFF fallback: load selected CFF (if any) and compute effective values.
cff_dir = get(ENV, "CFF_DIR", "packagedata")
cff_source = clean_field(get(responses, "cff-source", ""))
cff = Dict{String, Any}()
    if !isempty(cff_source) && cff_source != "Supplying a new software record"
    stem = cff_source
    if endswith(lowercase(stem), ".jl")
        stem = stem[1:end-3]
    end
    cff_path = joinpath(cff_dir, stem * ".yaml")
    if isfile(cff_path)
        cff = load_cff(cff_path)
    else
        @warn "Selected software record not found: $cff_source"
    end
end

function effective(id::String)
    v = get_field(id)
    if !isempty(v)
        return v
    end
    cff_key = get(CFF_FIELD_MAP, id, nothing)
    if cff_key !== nothing
        return cff_value(cff, cff_key)
    end
    return ""
end

# Task field getter: form value wins; otherwise fall back to the selected
# record's nested `task:` block description.
get_task_field(id::String) = begin
    v = get_field(id)
    if !isempty(v)
        return v
    end
    return cff_task_value(cff, id)
end

# Required fields (effective values; form may be blank when CFF supplies them).
title = effective("software-title")
message = effective("one-line-message")
sw_type = effective("software-type")
url = effective("url")
version = effective("version")
date_released = effective("release-date")
is_registered = lowercase(effective("registered")) == "true"
uuid_val = is_registered ? effective("uuid") : "notregistered"

# Collect missing required fields instead of hard-failing so the YAML is still
# generated and the gap can be reported in the PR.
required_fields = [
    ("software-title", "Software Title", title),
    ("one-line-message", "One-line Message", message),
    ("software-type", "Software Type", sw_type),
    ("url", "URL where the software is located", url),
    ("version", "Version", version),
    ("release-date", "Release Date", date_released),
]
missing_required = String[]
present_labels = String[]
missing_labels = String[]
for (fid, label, val) in required_fields
    if isempty(val)
        push!(missing_required, fid)
        push!(missing_labels, label)
        @warn "Missing required field: $label"
    else
        push!(present_labels, label)
    end
end

if is_registered && (isempty(uuid_val) || uuid_val == "notregistered" ||
        !occursin(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", uuid_val))
    push!(missing_required, "uuid")
    push!(missing_labels, "UUID")
end

abstract_text = effective("abstract")
source_url = effective("source-url")
date_updated = effective("date-updated")
authors = parse_authors(effective("authors"))
additional_tasks = get_field("additional-tasks")

# Graph types: validated checkbox keywords plus open-ended entries, deduplicated.
# CFF graphtype values form the baseline so unchecked boxes on an edit don't
# wipe out graphtypes inherited from the existing record.
known_graph_types = Set(graphtype_keywords)
cff_graph_types = String[]
if !isempty(cff) && haskey(cff, "graphtype")
    cff_gts = cff["graphtype"]
    if isa(cff_gts, AbstractVector)
        for gt in cff_gts
            gt_str = strip(string(gt))
            if !isempty(gt_str)
                push!(cff_graph_types, gt_str)
            end
        end
    end
end
checkbox_graph_types = String[]
for gt in split(get_field("graph-types"), r"[\n,]+")
    gt = strip(gt)
    isempty(gt) && continue
    gt in known_graph_types && push!(checkbox_graph_types, gt)
end
open_graph_types = String[]
for gt in split(get_field("graph-types-open"), ",")
    gt = strip(gt)
    !isempty(gt) && push!(open_graph_types, gt)
end
all_graph_types = unique(vcat(cff_graph_types, checkbox_graph_types, open_graph_types))

task_blocks = build_task_blocks(fields, get_task_field)

out_lines = String[
    "title: $(escape_yaml_str(title))",
    "type: $(escape_yaml_str(sw_type))",
    "message: $(escape_yaml_str(message))",
    "url: $(escape_yaml_str(url))",
    "version: $(escape_yaml_str(version))",
    "date-released: $(escape_yaml_str(date_released))",
    "registered: $(is_registered ? "true" : "false")",
    "uuid: $(escape_yaml_str(uuid_val))",
]
if isempty(task_blocks)
    push!(out_lines, "task: []")
else
    push!(out_lines, "task:")
    append!(out_lines, task_blocks)
end
push!(out_lines, "date-curated: \"0000-00-00\"")
add_optional!(out_lines, "date-updated", date_updated)
add_optional!(out_lines, "source-url", source_url)
add_optional!(out_lines, "abstract", abstract_text)
add_str_list!(out_lines, "graphtype", all_graph_types)
add_name_list!(out_lines, "authors", authors)

out_dir = get(ENV, "OUTPUT_DIR", "packagedata")
mkpath(out_dir)
file_title = isempty(title) ? (isempty(cff_source) || cff_source == "Supplying a new software record" ? "software-entry" : cff_source) : title
    # Strip .jl suffix for filename stem
    if endswith(lowercase(file_title), ".jl")
        file_title = file_title[1:end-3]
    end
    full_path = joinpath(out_dir, output_filename(file_title))
write(full_path, join(out_lines, "\n") * "\n")

normalized_rel_path = replace(normpath(full_path), "\\" => "/")
write_github_env("SOFTWARE_TITLE", title)
write_github_env("SOFTWARE_SLUG", sanitize_slug(title))
write_github_env("TARGET_FILE", normalized_rel_path)
write_github_env("ADDITIONAL_TASKS", additional_tasks)
write_github_env("GRAPH_TYPES_OPEN", join(open_graph_types, ", "))
write_github_env("MISSING_REQUIRED", join(missing_required, ", "))
write_github_env("MISSING_REQUIRED_LABELS", join(missing_labels, ", "))

source_type = isempty(cff_source) || cff_source == "Supplying a new software record" ? "new" : "edit"
write_github_env("SOURCE_TYPE", source_type)

println("Generated $(normalized_rel_path)")