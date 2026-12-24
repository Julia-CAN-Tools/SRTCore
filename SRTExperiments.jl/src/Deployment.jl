# Configure TX/RX independently. A physical bus usually uses one interface.
# Separate virtual interfaces are useful when testing on the same Linux host.
"""
Construct transmit/receive routes from role_groups and explicit state/command catalogs.
Apply limits to command routes; return (tx, rx) without opening a device.
"""
function gateway_routes(bus,role; role_groups, state_catalog, command_catalog, limits)
    output,input = role_groups(role)
    if role == :plant
        tx = SRTCANGateway.TransmitRoute(bus,output,state_catalog)
        rx = SRTCANGateway.ReceiveRoute(bus,input,:gateway,command_catalog;limits)
    else
        tx = SRTCANGateway.TransmitRoute(bus,output,command_catalog;limits)
        rx = SRTCANGateway.ReceiveRoute(bus,input,:gateway,state_catalog)
    end
    tx,rx
end

"""
Open the explicitly configured CAN interfaces, run shared transmit/receive services until
stop and close both devices in finally. Catalogs, role mapping and command limits are
required; physical transmission requires explicit authorization.
"""
function run_gateway!(bus,role; interface, receive_interface=interface,
                      physical=false, stop=()->false, role_groups, state_catalog, command_catalog, limits)
    tx,rx = gateway_routes(bus,role;role_groups,state_catalog,command_catalog,limits)
    tx_device = SRTCANGateway.open_can(interface;physical)
    rx_device = tx_device
    try
        if receive_interface != interface
            rx_device = SRTCANGateway.open_can(receive_interface;physical)
        end
        SRTCANGateway.run_gateway!(tx,rx,tx_device,rx_device;stop)
    finally
        try
            rx_device === tx_device || SRTCANGateway.close_can(rx_device)
        finally
            SRTCANGateway.close_can(tx_device)
        end
    end
end

"""
Build the application's model runtime, queue its start request and run until stopped. Return
scheduler results; throw on startup rejection or a latched runtime fault. The caller owns
the bus.
"""
function run_model!(build_model,bus,role; stop=()->false, kwargs...)
    runtime = build_model(bus,role;kwargs...)
    """
    Queue a pending request after checking session, target and nonzero ID. Return its atomic
    status; reject mismatched requests and mark queue overflow as :full.
    """
    submit!(runtime,Request(bus.session,runtime.target,1,:start)) == :pending || error("could not start model")
    result = SystemSimulator.run!(runtime;stop)
    runtime.fault && error("model runtime faulted")
    result
end
