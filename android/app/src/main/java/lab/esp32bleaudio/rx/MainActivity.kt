package lab.esp32bleaudio.rx

import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource

/** 分頁跟 iOS 一樣：裝置、錄音、診斷、設定（ADR 0021）。 */
enum class Tab(val title: String, val icon: Int) {
    Device("裝置", android.R.drawable.stat_sys_data_bluetooth),
    Recordings("錄音", android.R.drawable.ic_btn_speak_now),
    Diagnostics("診斷", android.R.drawable.ic_menu_info_details),
    Settings("設定", android.R.drawable.ic_menu_preferences),
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.i("ErhYu", "started")
        enableEdgeToEdge()
        val rx = (application as ErhYuApp).rx
        setContent { MaterialTheme { App(rx) } }
    }
}

@Composable
fun App(rx: RxController) {
    var tab by rememberSaveable { mutableStateOf(Tab.Device) }
    // 放在這裡：切到設定再回來，還在同一段錄音
    var openRecording by rememberSaveable { mutableStateOf<String?>(null) }
    val view = LocalView.current
    LaunchedEffect(rx.keepScreenOn) { view.keepScreenOn = rx.keepScreenOn }
    Scaffold(
        bottomBar = {
            NavigationBar {
                Tab.entries.forEach { t ->
                    NavigationBarItem(
                        selected = tab == t,
                        onClick = { tab = t },
                        icon = { Icon(painterResource(t.icon), contentDescription = null) },
                        label = { Text(t.title) },
                    )
                }
            }
        },
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
            when (tab) {
                Tab.Device -> DeviceScreen(rx)
                Tab.Recordings -> RecordingsScreen(rx.store, rx.notes, rx.snapshot.liveFile?.id, openRecording, { openRecording = it }) { tab = Tab.Settings }
                Tab.Diagnostics -> DiagnosticsScreen(rx)
                Tab.Settings -> SettingsScreen(rx.notes)
            }
        }
    }
}
