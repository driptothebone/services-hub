# App icon identity

The app target packages the yellow CRT icon at `Resources/ServicesHubCRT.icns`, as named in `Info-Services.plist`. It includes ten standard and Retina icon slots. The widget has no separate app icon. Launch at Login uses `SMAppService.mainApp`, not a login helper bundle.

If macOS shows an old icon, check whether another build with bundle identifier `com.local.servicesapp` is still installed or registered. macOS may show cached artwork for a copy with the same identifier.

The regression checks pin the icon artwork and verify the Xcode project and plist wiring.
