const PLOTLY_VERSION = "3.7.0"
const PLOTLY_JS = Bonito.Asset(
    joinpath(@__DIR__, "..", "assets", "plotly-$PLOTLY_VERSION.min.js");
    name="Plotly",
)

mutable struct PlotlyPanelState
    definition::PlotDef
    cursors::Vector{UInt64}
    generation::Int
    updates::Observable{Any}
end

"""
Translate a trace definition into an empty Plotly scatter trace with configured label, line
and marker options.
"""
function _plotly_trace(trace::TraceDef)
    mode = if trace.mode === :scatter
        "markers"
    elseif trace.mode === :linesscatter
        "lines+markers"
    else
        "lines"
    end
    result = Dict{String,Any}(
        "x" => Float64[],
        "y" => Float64[],
        "name" => trace.label,
        "type" => "scatter",
        "mode" => mode,
        "hovertemplate" => "%{x:.3f}, %{y:.3f}<extra>$(trace.label)</extra>",
    )
    trace.color === nothing || (result["line"] = Dict("color" => string(trace.color)))
    trace.linestyle === nothing ||
        (result["line"] = merge(
            get(result, "line", Dict{String,Any}()),
            Dict("dash" => string(trace.linestyle)),
        ))
    return result
end

"""
Build themed Plotly axes, legend and layout options, preserving user view state with the graph ID.
"""
function _plotly_layout(definition::PlotDef)
    axis_style = Dict{String,Any}(
        "gridcolor" => "rgba(255,255,255,0.08)",
        "zerolinecolor" => "rgba(255,255,255,0.15)",
        "tickfont" => Dict("color" => TEXT_SECONDARY),
        "titlefont" => Dict("color" => TEXT_PRIMARY),
        "automargin" => true,
    )
    return Dict{String,Any}(
        "title" => Dict("text" => definition.title, "font" => Dict("color" => "#ffffff", "size" => 16)),
        "paper_bgcolor" => DARK_BG,
        "plot_bgcolor" => CARD_BG,
        "font" => Dict("color" => TEXT_PRIMARY),
        "margin" => Dict("l" => 65, "r" => 20, "t" => 48, "b" => 55),
        "xaxis" => merge(copy(axis_style), Dict("title" => Dict("text" => definition.xaxis))),
        "yaxis" => merge(copy(axis_style), Dict("title" => Dict("text" => definition.yaxis))),
        "legend" => Dict("orientation" => "h", "y" => 1.02, "x" => 1.0, "xanchor" => "right", "yanchor" => "bottom"),
        "autosize" => true,
        "uirevision" => definition.graph_id,
    )
end

"""
Create a plot DOM element and per-panel cursor state, installing initialization and
incremental-update JavaScript for the Bonito session. Return (element, state).
"""
function build_plotly_panel(session::Session, definition::PlotDef)
    element = DOM.div(; id=definition.graph_id, class="srt-plot-cell")
    traces = [_plotly_trace(trace) for trace in definition.traces]
    layout = _plotly_layout(definition)
    config = Dict{String,Any}(
        "responsive" => true,
        "displaylogo" => false,
        "scrollZoom" => true,
    )
    updates = Observable{Any}(nothing)

    Bonito.onload(session, element, js"""function (element) {
        // Bonito can deserialize numeric vectors as typed arrays. Plotly
        // requires initial, reset and appended arrays to have identical types.
        const samples = rows => Array.from(rows, row => Array.from(row));
        element._srtApply = (payload) => {
            if (payload.clear) {
                const empty = element.data.map(() => []);
                window.Plotly.restyle(element, {x: empty, y: empty});
            }
            if (payload.indices.length) window.Plotly.extendTraces(
                element, {x: samples(payload.x), y: samples(payload.y)},
                payload.indices, payload.maxpoints
            );
        };
        element._srtPlotlyQueue = [];
        const initialize = () => {
            if (!window.Plotly) {
                window.setTimeout(initialize, 10);
                return;
            }
            const initial = $(traces).map(trace => ({...trace, x: [], y: []}));
            window.Plotly.newPlot(element, initial, $(layout), $(config)).then(() => {
                element._srtPlotlyReady = true;
                for (const payload of element._srtPlotlyQueue) {
                    element._srtApply(payload);
                }
                element._srtPlotlyQueue = [];
            });
        };
        initialize();
    }""")

    Bonito.onjs(session, updates, js"""function (payload) {
        if (!payload) return;
        const element = document.getElementById($(definition.graph_id));
        if (!element) return;
        if (!element._srtPlotlyReady) {
            element._srtPlotlyQueue = element._srtPlotlyQueue || [];
            element._srtPlotlyQueue.push(payload);
            return;
        }
        element._srtApply(payload);
    }""")

    return element, PlotlyPanelState(definition, zeros(UInt64,length(traces)), 0, updates)
end

"""
Fetch new paired x/y history per trace and emit incremental Plotly updates. Reset cursors on
experiment generation change; return false when there is nothing to send.
"""
function update_plotly_panel!(
    panel::PlotlyPanelState,
    client::Union{TcpClient,ExperimentCoordinator};
    maxpoints::Int=1000,
)
    definition = panel.definition
    generation = client isa TcpClient ? 0 : client.generation
    clear = panel.generation != generation
    clear && fill!(panel.cursors,0)
    panel.generation = generation
    xs, ys, indices = Vector{Float64}[], Vector{Float64}[], Int[]
    for (i,trace) in enumerate(definition.traces)
        c = client isa TcpClient ? client : client.clients[trace.endpoint]
        # Pair x and y atomically on this trace's own simulation clock.
        @lock c.lock begin
            x, nx = get_history_since(c,definition.x_signal,panel.cursors[i])
            y, ny = get_history_since(c,trace.signal,panel.cursors[i])
            n = min(length(x),length(y))
            n == 0 && continue
            push!(xs,x[end-n+1:end])
            push!(ys,y[end-n+1:end])
            push!(indices,i-1)
            panel.cursors[i] = min(nx,ny)
        end
    end
    isempty(indices) && !clear && return false
    panel.updates[] = Dict{String,Any}("x"=>xs,"y"=>ys,"indices"=>indices,
                                       "maxpoints"=>maxpoints,"clear"=>clear)
    return true
end
