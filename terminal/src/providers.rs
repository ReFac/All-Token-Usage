pub const ALL: &[(&str, &str)] = &[
    ("codex", "Codex"),
    ("claude", "Claude Code"),
    ("antigravity", "Antigravity"),
    ("grok", "Grok Build CLI"),
    ("cursor", "Grok Build"),
    ("opencode", "OpenCode"),
    ("zcode", "ZCode"),
    ("kimi", "KIMI"),
    ("devin", "Devin"),
    ("minimax", "MiniMax"),
    ("acode", "AStudio"),
    ("kiro", "Kiro"),
    ("gemini", "Gemini CLI"),
    ("opensquilla", "OpenSquilla"),
    ("openclaw", "OpenClaw"),
    ("every-code", "Every Code"),
    ("hermes", "Hermes Agent"),
    ("copilot", "GitHub Copilot App / CLI"),
    ("copilot-chat", "GitHub Copilot Chat / Legacy CLI"),
    ("omp", "oh-my-pi"),
    ("codebuddy", "CodeBuddy"),
    ("workbuddy", "WorkBuddy"),
    ("workbuddy-ai", "WorkBuddy AI"),
    ("kilo-cli", "Kilo CLI"),
    ("kilocode", "Kilo Code"),
    ("omo", "OmO"),
    ("pi", "pi"),
    ("dots", "Dots"),
    ("prime-agent", "Prime Agent"),
    ("craft", "Craft Agents"),
    ("reasonix", "Reasonix"),
    ("muse", "Muse Code"),
    ("roocode", "Roo Code"),
    ("zed", "Zed Agent"),
    ("goose", "Goose"),
    ("droid", "Droid"),
    ("mimo", "Mimo Code"),
    ("dumate", "DuMate"),
    ("qoder", "Qoder"),
    ("qoder-cn", "Qoder CN"),
    ("lmstudio", "LM Studio"),
    ("unsloth", "Unsloth Studio"),
    ("anythingllm", "AnythingLLM Desktop"),
    ("cline", "Cline CLI v3"),
    ("minimax-code", "MiniMax Code"),
    ("command-code", "Command Code"),
    ("deepai", "DeepAI Code"),
    ("claude-science", "Claude Science"),
    ("dsh", "DeepSeek Harness"),
    ("trae", "TRAE International"),
    ("trae-cn", "TRAE Work CN"),
];

pub fn title(id: &str) -> &str {
    ALL.iter()
        .find(|(key, _)| *key == id)
        .map_or(id, |(_, name)| name)
}

fn folded(text: &str) -> String {
    text.to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect()
}

pub fn identify(input: &str) -> Option<&'static str> {
    let input = input.trim();
    if let Some((id, _)) = ALL
        .iter()
        .find(|(id, name)| id.eq_ignore_ascii_case(input) || name.eq_ignore_ascii_case(input))
    {
        return Some(id);
    }
    let key = folded(input);
    match key.as_str() {
        "codexcli" => Some("codex"),
        "grokbuilddesktop" => Some("cursor"),
        "kimicli" | "kimicode" => Some("kimi"),
        "pidots" => Some("dots"),
        "githubcopilot" | "copilotcli" => Some("copilot"),
        "githubcopilotchat" | "copilototel" => Some("copilot-chat"),
        "traeintl" => Some("trae"),
        _ => ALL
            .iter()
            .find(|(id, name)| folded(id) == key || folded(name) == key)
            .map(|(id, _)| *id),
    }
}
