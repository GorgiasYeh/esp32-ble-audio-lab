// 「設定」分頁：Claude API key、手機上的模型（轉文字、草稿）、翻譯的預設語言。對應 iOS SettingsView.swift。
package lab.esp32bleaudio.rx

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import lab.esp32bleaudio.core.Summarizer
import lab.esp32bleaudio.core.TranslatedNotes

@Composable
fun SettingsScreen(notes: NotesStore) {
    var input by remember { mutableStateOf("") } // 不用 rememberSaveable：金鑰不該寫進系統保存的畫面狀態
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).imePadding().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("設定", style = MaterialTheme.typography.titleLarge)
        Section("Claude API key") {
            if (notes.hasApiKey) {
                Text("✓ 已儲存（用這支手機的 Keystore 加密）", color = OkGreen)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = notes::testKey, enabled = !notes.testingKey) { Text(if (notes.testingKey) "測試中…" else "測試連線") }
                    TextButton(onClick = notes::deleteKey) { Text("刪除金鑰", color = MaterialTheme.colorScheme.error) }
                }
            }
            OutlinedTextField(
                input, { input = it }, Modifier.fillMaxWidth(), singleLine = true,
                label = { Text(if (notes.hasApiKey) "換一把金鑰（sk-ant-…）" else "貼上金鑰（sk-ant-…）") },
                visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password),
            )
            Button(onClick = { notes.saveKey(input); input = "" }, enabled = input.isNotBlank()) { Text("儲存") }
            notes.keyStatus?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
            Note("用來產生摘要（${Summarizer.DEFAULT_MODEL}）。到 platform.claude.com → API Keys 建立。只存在這支手機，不會備份到雲端。產生摘要時會把逐字稿送到 Anthropic。")
        }
        Section("轉文字（手機上）") {
            val allow = rememberSpeechPermission(notes) {}
            ModelStatus(notes.speechState, "這支手機不支援繁體中文語音辨識。", "還沒下載語音模型；在錄音詳細頁按「轉文字」會先下載。")
            if (notes.speechState == ModelState.NEEDS_PERMISSION) {
                Button(onClick = allow) { Text("允許") }
                Note(SPEECH_PERMISSION_NOTE)
            }
            Note("可以用之後，錄完會自動轉文字。用 Google ML Kit 在手機上辨識，錄音不離開手機，但 ML Kit 會把使用統計（不含內容）傳給 Google。")
        }
        Section("摘要草稿（手機上）") {
            ModelStatus(notes.nanoState, "這支手機沒有 Gemini Nano，不能產生草稿。", "還沒下載模型；在錄音詳細頁按「產生草稿」會先下載（檔案很大，建議用 Wi-Fi）。")
            if (notes.nanoState != ModelState.UNSUPPORTED) Row(
                Modifier.fillMaxWidth().toggleable(notes.autoDraft, role = Role.Switch) { notes.autoDraft = it },
                verticalAlignment = Alignment.CenterVertically,
            ) { Text("轉完文字自動產生草稿", Modifier.weight(1f)); Switch(notes.autoDraft, onCheckedChange = null) }
            Note("免費、離線，逐字稿不離開手機。品質比 Claude 摘要差，只整理重點，不產生決議與待辦。")
        }
        Section("翻譯（手機上）") {
            val choices = listOf(NotesStore.AUTO to "手機語言（同語言時改英文）") + notes.targetChoices("").map { it to TranslatedNotes.displayName(it) }
            for ((id, name) in choices) Row(
                Modifier.fillMaxWidth().selectable(notes.translationTarget == id, role = Role.RadioButton) { notes.translationTarget = id },
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) { RadioButton(notes.translationTarget == id, onClick = null, Modifier.padding(vertical = 8.dp)); Text(name) }
            Note("預設的目標語言；在錄音詳細頁選語言也會改這裡。用 Google ML Kit 在手機上翻譯，文字不離開手機，但 ML Kit 會把使用統計（不含內容）傳給 Google。")
        }
    }
    ErrorDialog(notes.error) { notes.error = null }
}

@Composable
private fun ModelStatus(state: ModelState, unsupported: String, needsDownload: String) = when (state) {
    ModelState.CHECKING -> Note("檢查中…")
    ModelState.READY -> Text("✓ 可以用", color = OkGreen)
    ModelState.UNSUPPORTED -> Text(unsupported)
    ModelState.NEEDS_PERMISSION -> Text("還沒有權限")
    ModelState.NEEDS_DOWNLOAD -> Text(needsDownload)
    ModelState.DOWNLOADING -> Text("系統正在下載模型…")
}

const val SPEECH_PERMISSION_NOTE = "系統會問麥克風權限：App 不會開麥克風，是 Google 的語音辨識讀錄音檔也需要它。"

/** 有權限就直接做 [action]；沒有就先問。被拒絕過、系統不再詢問時，提示去系統設定打開。 */
@Composable
fun rememberSpeechPermission(notes: NotesStore, action: () -> Unit): () -> Unit {
    val context = LocalContext.current
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        notes.refreshModelStates()
        if (ok) action() else notes.error = "沒有麥克風權限就不能轉文字。可以到系統設定 > 應用程式 > 耳語 > 權限打開。"
    }
    return { if (MlKitSpeech.hasPermission(context)) action() else launcher.launch(MlKitSpeech.PERMISSION) }
}
