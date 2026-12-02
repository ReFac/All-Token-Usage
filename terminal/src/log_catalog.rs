// On-disk locations relative to the collecting account's home.
pub struct Layout {
    pub root: &'static str,
    pub variable: &'static str,
    pub patterns: &'static [&'static str],
    pub marker: Option<&'static str>,
}

pub fn layout(provider: &str) -> Option<Layout> {
    let (root, variable, patterns, marker): (_, _, &[&str], _) = match provider {
        "acode" => (
            ".acode",
            "TOKENTRACKER_ACODE_HOME",
            &[
                "sessions/**/rollout-*.jsonl*",
                "archived_sessions/rollout-*.jsonl*",
            ],
            Some("config.toml"),
        ),
        "cline" => (
            ".cline/data/sessions",
            "TOKENTRACKER_CLINE_SESSIONS_DIR",
            &["*/*.messages.json"],
            None,
        ),
        "codebuddy" => (
            ".codebuddy",
            "CODEBUDDY_CONFIG_DIR",
            &["projects/**/*.jsonl"],
            Some("settings.json"),
        ),
        "command-code" => (
            ".commandcode",
            "TOKENTRACKER_COMMANDCODE_HOME",
            &["projects/*/*.jsonl"],
            None,
        ),
        "craft" => (
            ".craft-agent",
            "CRAFT_CONFIG_DIR",
            &[
                "workspaces/*/sessions/*/session.jsonl",
                "workspaces/*/sessions/*/session.json",
            ],
            Some("config.json"),
        ),
        "deepai" => (
            ".deepai-code/userdata",
            "TOKENTRACKER_DEEPAI_CODE_USERDATA",
            &["deepai/pi/*/sessions/**/*.jsonl"],
            None,
        ),
        "dots" => (
            ".pi/agent",
            "PI_CODING_AGENT_DIR",
            &["sessions/**/*.jsonl"],
            None,
        ),
        "droid" => (
            ".factory/sessions",
            "DROID_SESSIONS_DIR",
            &["**/*.settings.json", "**/settings.json"],
            None,
        ),
        "dsh" => (
            ".dsh",
            "DSH_HOME",
            &[
                "sessions/**/session*.jsonl",
                "sessions/**/session*.jsonl.zstd",
            ],
            None,
        ),
        "every-code" => (
            ".code",
            "CODE_HOME",
            &["sessions/**/rollout-*.jsonl*"],
            Some("config.toml"),
        ),
        "gemini" => (
            ".gemini",
            "GEMINI_HOME",
            &["tmp/*/chats/session-*.json", "tmp/*/chats/session-*.jsonl"],
            Some("settings.json"),
        ),
        "lmstudio" => (
            ".lmstudio",
            "TOKENTRACKER_LMSTUDIO_HOME",
            &["server-logs/**/*.log"],
            None,
        ),
        "minimax-code" => (
            ".minimax",
            "TOKENTRACKER_MINIMAX_HOME",
            &["v2/sessions/*/*/*/*/messages.jsonl"],
            None,
        ),
        "muse" => (
            ".local/share/muse",
            "TOKENTRACKER_MUSE_HOME",
            &["sessions/**/session.jsonl"],
            None,
        ),
        "omo" => (
            ".omo/agent",
            "TOKENTRACKER_OMO_AGENT_DIR",
            &["sessions/**/*.jsonl"],
            None,
        ),
        "omp" => (
            ".omp/agent",
            "TOKENTRACKER_OMP_AGENT_DIR",
            &["sessions/**/*.jsonl"],
            None,
        ),
        "openclaw" => (
            ".openclaw",
            "OPENCLAW_STATE_DIR",
            &["agents/*/sessions/*.jsonl"],
            Some("openclaw.json"),
        ),
        "pi" => (
            ".pi/agent",
            "PI_CODING_AGENT_DIR",
            &["sessions/**/*.jsonl"],
            None,
        ),
        "prime-agent" => (
            ".prime/agent",
            "TOKENTRACKER_PRIME_AGENT_DIR",
            &["sessions/**/*.jsonl"],
            None,
        ),
        "reasonix" => (
            ".reasonix",
            "TOKENTRACKER_REASONIX_HOME",
            &["**/*.jsonl.telemetry.json"],
            None,
        ),
        "workbuddy" => (
            ".workbuddy",
            "WORKBUDDY_HOME",
            &["projects/**/*.jsonl"],
            Some("settings.json"),
        ),
        "workbuddy-ai" => (
            ".workbuddy-ai",
            "WORKBUDDY_AI_HOME",
            &["projects/**/*.jsonl"],
            Some("settings.json"),
        ),
        _ => return None,
    };
    Some(Layout {
        root,
        variable,
        patterns,
        marker,
    })
}

pub fn commands(provider: &str) -> &'static [&'static str] {
    match provider {
        "acode" => &["acode", "astudio"],
        "claude-science" => &["claude-science"],
        "cline" => &["cline"],
        "codebuddy" => &["codebuddy"],
        "command-code" => &["command-code"],
        "copilot" => &["copilot"],
        "craft" => &["craft-agent"],
        "deepai" => &["deepai-code"],
        "devin" => &["devin"],
        "droid" => &["droid"],
        "dsh" => &["deepseek-harness"],
        "gemini" => &["gemini"],
        "hermes" => &["hermes-agent"],
        "kilo-cli" => &["kilo", "kilo-cli"],
        "kiro" => &["kiro-cli"],
        "lmstudio" => &["lms"],
        "mimo" => &["mimo-code", "mimocode"],
        "minimax-code" => &["mimicc"],
        "muse" => &["muse"],
        "omo" => &["omo"],
        "omp" => &["omp"],
        "openclaw" => &["openclaw"],
        "opensquilla" => &["opensquilla"],
        "pi" => &["pi"],
        "prime-agent" => &["prime-agent"],
        "qoder" => &["qodercli"],
        "qoder-cn" => &["qodercn", "qodercn-cli"],
        "reasonix" => &["reasonix"],
        "unsloth" => &["unsloth-studio"],
        "workbuddy" => &["workbuddy"],
        "workbuddy-ai" => &["workbuddy-ai"],
        _ => &[],
    }
}

pub fn app_names(provider: &str) -> &'static [&'static str] {
    match provider {
        "anythingllm" => &["AnythingLLM", "AnythingLLM Desktop"],
        "codebuddy" => &["CodeBuddy", "CodeBuddy IDE"],
        "craft" => &["Craft Agents", "Craft Agent"],
        "goose" => &["Goose"],
        "kiro" => &["Kiro", "Kiro CLI"],
        "lmstudio" => &["LM Studio"],
        "openclaw" => &["OpenClaw"],
        "opensquilla" => &["OpenSquilla"],
        "qoder" => &["Qoder"],
        "qoder-cn" => &["Qoder CN", "QoderCN"],
        "trae" => &["TRAE"],
        "trae-cn" => &["TRAE CN", "TRAE Work CN"],
        "unsloth" => &["Unsloth Studio"],
        "workbuddy" => &["WorkBuddy"],
        "workbuddy-ai" => &["WorkBuddy AI"],
        "zed" => &["Zed"],
        _ => &[],
    }
}
