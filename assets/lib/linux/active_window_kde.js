function print(str) {
    console.info('Nyrna KDE Wayland: ' + str);
}

print('Setting up persistent active window listener');

function windowToJson(window) {
    return JSON.stringify({
        caption: window.caption,
        pid: window.pid,
        internalId: window.internalId,
    });
}

function sendActiveWindowUpdate(window) {
    // When nothing has focus (e.g. the last window was minimized) report an
    // empty window so Nyrna doesn't keep a stale active window around.
    let windowJson = window
        ? windowToJson(window)
        : JSON.stringify({ caption: '', pid: 0, internalId: '' });

    if (!window) print('No active window');

    callDBus(
        'codes.merritt.Nyrna',
        '/',
        'codes.merritt.Nyrna',
        'updateActiveWindow',
        windowJson,
        (result) => {
            if (result) {
                print('Updated active window on DBus');
            } else {
                print('Failed to update active window on DBus');
            }
        }
    );
}

// Send the current active window immediately on load.
sendActiveWindowUpdate(workspace.activeWindow);

// Listen for every subsequent focus change.
workspace.windowActivated.connect(sendActiveWindowUpdate);
