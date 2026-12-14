# Workshop seats — zigui + Portico (E12 / R03)

Open a native seat counter and reserve seats from either the window or a local HTTP client. Both see the same three seats. Closing the window stops the server and discards the count.

## Build and run

Use Zig **0.17.1** on Windows x64 with full `zigui` and `portico` checkouts side by side (the directories must have those names). Start in the zigui checkout:

```powershell
cd examples/ecosystem
zig build test --summary all
zig build
zig build run
```

The installed program is `zig-out/bin/ecosystem.exe`. No WebView, database, Node.js, or separate service is needed. Zig may resolve the frameworks' existing build dependencies on first use. Run the commands **inside this example**; neither framework's root build invokes it.

Click **Reserve** once. Copy the **port number** from the URL at the bottom of the window into a second PowerShell terminal:

```powershell
$port = Read-Host 'Port shown in the window'
$url = "http://127.0.0.1:$port/seats"
curl.exe -i $url
curl.exe -i -X POST "$url/reserve"
```

The GET should show `{"reserved":1,"capacity":3}`. The POST should return `200` with two reservations and the window should show **2 of 3 reserved** on its next refresh. Reserve twice more: the first fills the workshop, the second returns `409 Conflict` over HTTP or shows a full message in the window. Click **Release** to make room. Close the window to exit.

This is a disposable, unauthenticated demo. It binds only to `127.0.0.1` on an OS-assigned port. Other local clients can change the count. Do not use it for real bookings or expose it publicly.

## Decision: compose in the application, not the frameworks

The example alone imports the published `zigui_ui` and `portico` modules via local package dependencies. Neither framework needs the other installed. A shared application service avoids two copies of the booking rules and avoids making the UI send requests to itself. The cost is that this combined build needs compatible sibling checkouts.

- The window emits intents. The UI thread consumes them after drawing and samples the service before drawing, refreshing idle windows every 250 ms. Results are synchronous; no outstanding UI request can complete out of order.
- Portico injects the same atomic counter into its handlers. Server workers never access the view or a window handle. Full/empty operations leave the count unchanged.
- The host passes process allocation and I/O resources into the frameworks. It destroys the window and text system, discards pending input, stops and drains the listener, then releases the service. Portico requests cooperative cancellation after a 500 ms drain budget. Startup errors unwind owned resources and propagate to the caller.

The four tests exercise a real headless zigui click followed by an HTTP read, a Portico POST followed by a UI refresh, live listener shutdown with rejected restart, and capacity failure plus recovery. Request assertions use Portico's in-memory HTTP pipeline. The fixture binds ephemeral loopback ports; only the shutdown test starts the accept loop. No external server, fixed port, display, or timing sleeps are required for tests.

## Single-framework controls (E10 / E11)

Run these separately from the indicated checkout roots. Neither command loads this example's manifest.

- **zigui:** `zig build snapshot -- --out zig-out/counter.png` compiles and runs the headless counter renderer. On Windows, `zig build demo -- --hidden-smoke` also exercises the native demo without leaving a window open.
- **Portico:** `zig build test-users` runs the users tests. `zig build` compiles and installs the stock `hello` and `users` executables. The hello API tests run under the `test` step.
