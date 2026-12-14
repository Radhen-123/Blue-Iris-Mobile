package com.signaldirect.signal_direct_mobile

import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    private var streamPlugin: BlueIrisStreamPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        streamPlugin = BlueIrisStreamPlugin(
            textureRegistry = flutterEngine.renderer,
            messenger = flutterEngine.dartExecutor.binaryMessenger
        )
    }

    override fun onDestroy() {
        streamPlugin?.disposeAll()
        streamPlugin = null
        super.onDestroy()
    }
}

