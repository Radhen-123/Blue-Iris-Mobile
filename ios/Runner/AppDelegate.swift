import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var streamPlugin: BlueIrisStreamPlugin?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)

        if let controller = window?.rootViewController as? FlutterViewController {
            streamPlugin = BlueIrisStreamPlugin(
                textureRegistry: controller.engine.textureRegistry,
                messenger: controller.binaryMessenger
            )
        }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    override func applicationWillTerminate(_ application: UIApplication) {
        streamPlugin?.disposeAll()
        super.applicationWillTerminate(application)
    }
}
