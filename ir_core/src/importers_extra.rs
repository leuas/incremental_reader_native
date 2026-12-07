use crate::service::{CreateNodeInput, IncrementalReaderService, NodeFull};
use regex::Regex;
use std::fs;
use std::path::Path;
use std::process::Command;

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn format_inline_md(s: &str) -> String {
    let mut out = html_escape(s);
    // Inline code `code`
    let code_re = Regex::new(r"`([^`]+)`").unwrap();
    out = code_re.replace_all(&out, "<code>$1</code>").into_owned();
    // Bold **text**
    let bold_re = Regex::new(r"\*\*([^*]+)\*\*").unwrap();
    out = bold_re.replace_all(&out, "<b>$1</b>").into_owned();
    // Italic *text*
    let italic_re = Regex::new(r"\*([^*]+)\*").unwrap();
    out = italic_re.replace_all(&out, "<i>$1</i>").into_owned();
    // Links [text](url)
    let link_re = Regex::new(r"\[([^\]]+)\]\((https?://[^)]+)\)").unwrap();
    out = link_re
        .replace_all(&out, "<a href=\"$2\" target=\"_blank\">$1</a>")
        .into_owned();
    out
}

pub fn markdown_to_html_and_title(md: &str, fallback_title: &str) -> (String, String) {
    let mut title = String::new();
    let mut html_parts: Vec<String> = Vec::new();
    let mut in_code = false;
    let mut code_buf: Vec<String> = Vec::new();
    let mut in_list = false;

    for raw_line in md.lines() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") {
            if in_code {
                html_parts.push(format!("<pre><code>{}</code></pre>", html_escape(&code_buf.join("\n"))));
                code_buf.clear();
                in_code = false;
            } else {
                if in_list {
                    html_parts.push("</ul>".to_string());
                    in_list = false;
                }
                in_code = true;
            }
            continue;
        }
        if in_code {
            code_buf.push(raw_line.to_string());
            continue;
        }
        if trimmed.is_empty() {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("# ") {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            if title.is_empty() {
                title = rest.trim().to_string();
            }
            html_parts.push(format!("<h1>{}</h1>", format_inline_md(rest.trim())));
        } else if let Some(rest) = trimmed.strip_prefix("## ") {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            html_parts.push(format!("<h2>{}</h2>", format_inline_md(rest.trim())));
        } else if let Some(rest) = trimmed.strip_prefix("### ") {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            html_parts.push(format!("<h3>{}</h3>", format_inline_md(rest.trim())));
        } else if let Some(rest) = trimmed.strip_prefix("> ") {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            html_parts.push(format!("<blockquote>{}</blockquote>", format_inline_md(rest.trim())));
        } else if trimmed.starts_with("- ") || trimmed.starts_with("* ") {
            if !in_list {
                html_parts.push("<ul>".to_string());
                in_list = true;
            }
            html_parts.push(format!("<li>{}</li>", format_inline_md(trimmed[2..].trim())));
        } else {
            if in_list {
                html_parts.push("</ul>".to_string());
                in_list = false;
            }
            html_parts.push(format!("<p>{}</p>", format_inline_md(trimmed)));
        }
    }
    if in_list {
        html_parts.push("</ul>".to_string());
    }
    if in_code && !code_buf.is_empty() {
        html_parts.push(format!("<pre><code>{}</code></pre>", html_escape(&code_buf.join("\n"))));
    }
    if title.is_empty() {
        title = fallback_title.to_string();
    }
    (title, html_parts.join("\n"))
}

pub fn import_markdown_file(
    svc: &mut IncrementalReaderService,
    md_path: &Path,
    parent_id: Option<i64>,
    priority: f64,
) -> Result<NodeFull, String> {
    let raw = fs::read_to_string(md_path)
        .map_err(|e| format!("读取 Markdown 文件失败 ({}): {}", md_path.display(), e))?;
    let fallback_title = md_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("Markdown Article");
    let (title, mut body_html) = markdown_to_html_and_title(&raw, fallback_title);
    let source_name = md_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("local.md");
    body_html.push_str(&format!(
        "\n<hr class=\"sm-ref-hr\"><div class=\"sm-ref-block\"><b>#SuperMemo Reference:</b><br><b>#Title: {}</b><br><b>#Source: {}</b></div>",
        html_escape(&title),
        html_escape(source_name)
    ));
    svc.create_node(CreateNodeInput {
        node_type: "topic".to_string(),
        title,
        parent_id,
        content_html: Some(body_html),
        answer_html: Some(String::new()),
        priority: Some(priority),
    })
}

fn extract_readable_web_html(raw_html: &str, url: &str) -> (String, String) {
    // 1. Extract <title>
    let title_re = Regex::new(r"(?is)<title[^>]*>(.*?)</title>").unwrap();
    let title = title_re
        .captures(raw_html)
        .and_then(|c| c.get(1))
        .map(|m| {
            crate::db::strip_html_plain(m.as_str())
                .replace("&amp;", "&")
                .replace("&quot;", "\"")
                .replace("&#39;", "'")
        })
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| url.to_string());

    // 2. Strip scripts, styles, navs, headers, footers, asides, svgs, noscript
    let mut cleaned = raw_html.to_string();
    for tag in ["script", "style", "noscript", "svg", "nav", "header", "footer", "aside", "iframe", "form"] {
        if let Ok(re) = Regex::new(&format!(r"(?is)<{0}\b[^>]*>.*?</{0}>", tag)) {
            cleaned = re.replace_all(&cleaned, "").into_owned();
        }
    }

    // 3. Prefer <article>, then <main>, then <body>
    let mut body = cleaned.clone();
    for container in ["article", "main", "body"] {
        if let Ok(re) = Regex::new(&format!(r"(?is)<{0}\b[^>]*>(.*?)</{0}>", container)) {
            if let Some(cap) = re.captures(&cleaned) {
                if let Some(m) = cap.get(1) {
                    if crate::db::strip_html_plain(m.as_str()).len() > 80 {
                        body = m.as_str().to_string();
                        break;
                    }
                }
            }
        }
    }

    // Remove HTML comments
    if let Ok(comment_re) = Regex::new(r"(?s)<!--.*?-->") {
        body = comment_re.replace_all(&body, "").into_owned();
    }

    body.push_str(&format!(
        "\n<hr class=\"sm-ref-hr\"><div class=\"sm-ref-block\"><b>#SuperMemo Reference:</b><br><b>#Title: {}</b><br><b>#Source: {}</b></div>",
        html_escape(&title),
        html_escape(url)
    ));

    (title, body)
}

pub fn import_web_url(
    svc: &mut IncrementalReaderService,
    url: &str,
    parent_id: Option<i64>,
    priority: f64,
) -> Result<NodeFull, String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return Err("URL 必须以 http:// 或 https:// 开头".to_string());
    }
    let output = Command::new("/usr/bin/curl")
        .args([
            "-sSL",
            "--max-time",
            "20",
            "-A",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            trimmed,
        ])
        .output()
        .map_err(|e| format!("无法调用 curl 抓取网页: {}", e))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("抓取网页失败: {}", stderr.trim()));
    }

    let raw_html = String::from_utf8_lossy(&output.stdout).into_owned();
    if raw_html.trim().is_empty() {
        return Err("抓取到的网页内容为空".to_string());
    }

    let (title, body_html) = extract_readable_web_html(&raw_html, trimmed);
    svc.create_node(CreateNodeInput {
        node_type: "topic".to_string(),
        title,
        parent_id,
        content_html: Some(body_html),
        answer_html: Some(String::new()),
        priority: Some(priority),
    })
}
