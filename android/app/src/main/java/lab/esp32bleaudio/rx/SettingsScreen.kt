// 「設定」分頁：Claude API key。對應 iOS SettingsView.swift（草稿與翻譯的設定在 A6）。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import lab.esp32bleaudio.core.Summarizer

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
    }
}
