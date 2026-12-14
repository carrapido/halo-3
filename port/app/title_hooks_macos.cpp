// port/app: title-side hooks of the macOS build: the UI mouse tick, without the
// test harness's headless scenarios or IPC transport.
extern "C" {
bool h3_ipc_active = false;
}

void port_ui_mouse_tick();

void port_sim_scenario_tick(long, float)
{
    port_ui_mouse_tick();
}
