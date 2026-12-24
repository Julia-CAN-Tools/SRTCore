"""Endpoints start in declaration order and stop in reverse order."""
Base.@kwdef struct EndpointConfig
    name::Symbol
    host::String = "127.0.0.1"
    param_port::Int
    stream_port::Int
    ready_when::Dict{String,Float64} = Dict{String,Float64}()
    stopped_when::Dict{String,Float64} = Dict{String,Float64}()
end

Base.@kwdef struct ExperimentConfig
    duration::Float64 = 300.0
    synchronized::Bool = true
    timeout::Float64 = 3.0
    stale_after::Float64 = 1.0
end

"""One trace (line) on a plot."""
Base.@kwdef struct TraceDef
    endpoint::Symbol = :default
    signal::String                                    # e.g. "can_state.Theta1"
    label::String                                     # e.g. "theta1"
    color::Union{Symbol, Nothing} = nothing           # CSS color name, auto if nothing
    linestyle::Union{Symbol, Nothing} = nothing       # :solid, :dash, etc.
    mode::Symbol = :lines                             # :lines, :scatter, :linesscatter
end

"""One graph panel in the 2×2 grid."""
Base.@kwdef struct PlotDef
    graph_id::String
    title::String
    traces::Vector{TraceDef}
    xaxis::String = "Time [s]"
    yaxis::String = ""
    x_signal::String = "Time"                         # signal for x-axis
    user_selectable::Bool = true                      # show signal picker dropdown
end

"""One tunable parameter in the sidebar."""
Base.@kwdef struct ParamDef
    endpoint::Symbol = :default
    key::String                                       # param name sent to Julia runtime
    label::String                                     # display label
    min::Float64 = 0.0
    max::Float64 = 1.0
    step::Float64 = 0.1
    default::Float64 = 0.0
    kind::Symbol = :slider                            # :slider or :dropdown
    options::Union{Vector{Tuple{String,Float64}}, Nothing} = nothing  # for :dropdown
    group::String = ""                                # section header
end

"""Complete configuration for a simulator Bonito app."""
Base.@kwdef struct AppConfig
    title::String
    port::Int
    stream_port::Int = 0
    param_port::Int = 0
    params::Vector{ParamDef} = ParamDef[]
    plots::Vector{PlotDef} = PlotDef[]
    endpoints::Vector{EndpointConfig} = EndpointConfig[]
    experiment::ExperimentConfig = ExperimentConfig()
    include_reset::Bool = false
    interval_ms::Int = 200
    plot_max_points::Int = 1000
    sidebar_width::String = "280px"
    extra_params::Dict{String,Float64} = Dict{String,Float64}()
    param_builder::Union{Function, Nothing} = nothing # optional callable(widget_values) → param_dict
end

# Preserve the positional constructors from before endpoint routing.
"""
Construct a trace using the default endpoint for the compatibility positional API.
"""
TraceDef(signal,label,color,linestyle,mode) = TraceDef(:default,signal,label,color,linestyle,mode)
"""
Construct a parameter definition using the default endpoint for the compatibility positional API.
"""
ParamDef(key,label,lo,hi,step,value,kind,options,group) =
    ParamDef(:default,key,label,lo,hi,step,value,kind,options,group)
"""
Construct application configuration from the legacy positional fields, retaining defaults
for newer settings.
"""
AppConfig(title,port,stream,param,params,plots,reset,interval,points,width,extra,builder) =
    AppConfig(title,port,stream,param,params,plots,EndpointConfig[],ExperimentConfig(),
              reset,interval,points,width,extra,builder)
