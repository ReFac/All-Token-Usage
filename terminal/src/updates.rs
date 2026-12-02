//! Read official release metadata and verify archives before any platform installer sees them.
mod desktop;
mod install;
mod portable;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ring::{digest, signature};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    ffi::OsString,
    io::{self, Read, Write},
    path::Path,
    time::Duration,
};
use url::Url;

pub const LATEST: &str = "https://api.github.com/repos/ReFac/All-Token-Usage/releases/latest";
const API: &str = "https://api.github.com/repos/ReFac/All-Token-Usage/releases";
const RELEASES: &str = "https://github.com/ReFac/All-Token-Usage/releases";
const PUBLIC_KEY: &str = "DSSB65hsVNP2FnR26cKjM1pV00EjOKNM0/6hhMoUFzM=";
const MAX_MANIFEST: usize = 64 * 1024;
const MAX_ARCHIVE: usize = 100_000_000;
#[derive(Clone, Deserialize, Serialize)]
struct Asset {
    name: String,
    size: usize,
    digest: Option<String>,
    state: String,
}
#[derive(Deserialize)]
struct GitHubRelease {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    body: Option<String>,
    assets: Vec<Asset>,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Release {
    version: String,
    url: String,
    notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    github_assets: Option<Vec<Asset>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    github_signatures: Option<BTreeMap<String, String>>,
}
#[derive(Deserialize)]
struct Feed {
    version: String,
    url: String,
    notes: Option<String>,
}

fn version(text: &str) -> crate::Result<[u64; 3]> {
    let mut values = [0; 3];
    let mut pieces = text.split('.');
    for value in &mut values {
        let part = pieces.next().ok_or("Invalid release version.")?;
        if part.is_empty()
            || !part.bytes().all(|b| b.is_ascii_digit())
            || (part.len() > 1 && part.starts_with('0'))
        {
            return Err("Invalid release version.".into());
        }
        *value = part.parse()?;
    }
    if pieces.next().is_some() {
        return Err("Invalid release version.".into());
    }
    Ok(values)
}

fn allowed(url: &Url, official: bool) -> bool {
    url.scheme() == "https"
        && url.has_host()
        && url.username().is_empty()
        && url.password().is_none()
        && (!official
            || (url.port().is_none()
                && matches!(
                    url.host_str(),
                    Some(
                        "api.github.com"
                            | "github.com"
                            | "release-assets.githubusercontent.com"
                            | "objects.githubusercontent.com"
                    )
                )))
}
fn download(address: &str, limit: usize, official: bool) -> crate::Result<Vec<u8>> {
    Ok(response(address, limit, official)?
        .into_body()
        .with_config()
        .limit(limit as u64)
        .read_to_vec()?)
}
fn response(
    address: &str,
    limit: usize,
    official: bool,
) -> crate::Result<ureq::http::Response<ureq::Body>> {
    let mut url = Url::parse(address)?;
    let client: ureq::Agent = ureq::Agent::config_builder()
        .max_redirects(0)
        .timeout_global(Some(Duration::from_secs(if limit > MAX_ARCHIVE {
            300
        } else if limit > MAX_MANIFEST {
            75
        } else {
            18
        })))
        .build()
        .into();
    for _ in 0..=5 {
        if !allowed(&url, official) {
            return Err("The update URL or redirect is not trusted.".into());
        }
        let reply = client
            .get(url.as_str())
            .header("User-Agent", "All-Token-Usage")
            .header(
                "Accept",
                if url.host_str() == Some("api.github.com") {
                    "application/vnd.github+json"
                } else {
                    "*/*"
                },
            )
            .call()
            .map_err(|_| "The release could not be downloaded.")?;
        if reply.status().is_redirection() {
            let next = reply
                .headers()
                .get("location")
                .and_then(|x| x.to_str().ok())
                .ok_or("Invalid release redirect.")?;
            url = url.join(next)?;
            continue;
        }
        if reply.status().as_u16() != 200 {
            return Err("The release server did not return the requested file.".into());
        }
        return Ok(reply);
    }
    Err("Too many release redirects.".into())
}

fn github(data: &[u8]) -> crate::Result<Option<Release>> {
    let release: GitHubRelease = serde_json::from_slice(data)?;
    let Some(tag) = release.tag_name.strip_prefix('v') else {
        return Ok(None);
    };
    if release.draft || release.prerelease {
        return Ok(None);
    }
    version(tag)?;
    Ok(Some(Release {
        version: tag.into(),
        url: format!("{RELEASES}/tag/v{tag}"),
        notes: release.body,
        github_assets: Some(release.assets),
        github_signatures: None,
    }))
}
fn digest_hex(data: &[u8]) -> String {
    digest::digest(&digest::SHA256, data)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}
fn lookup<'a>(release: &'a Release, name: &str, maximum: usize) -> crate::Result<&'a Asset> {
    let mut matches = release
        .github_assets
        .iter()
        .flatten()
        .filter(|asset| asset.name == name && asset.state == "uploaded");
    let asset = matches
        .next()
        .ok_or("This release is missing the requested asset.")?;
    let hash = asset
        .digest
        .as_deref()
        .and_then(|s| s.strip_prefix("sha256:"));
    if matches.next().is_some()
        || !(1..=maximum).contains(&asset.size)
        || !hash.is_some_and(|s| {
            s.len() == 64
                && s.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
    {
        return Err("Invalid or ambiguous release asset metadata.".into());
    }
    Ok(asset)
}
fn asset_bytes(release: &Release, asset: &Asset) -> crate::Result<Vec<u8>> {
    let payload = download(
        &format!("{RELEASES}/download/v{}/{}", release.version, asset.name),
        asset.size,
        true,
    )?;
    verify_digest(asset, &payload)?;
    Ok(payload)
}
fn verify_digest(asset: &Asset, payload: &[u8]) -> crate::Result<()> {
    if payload.len() != asset.size
        || asset
            .digest
            .as_deref()
            .and_then(|s| s.strip_prefix("sha256:"))
            != Some(&digest_hex(payload))
    {
        return Err("Release asset size or checksum does not match.".into());
    }
    Ok(())
}
fn decode_signature(text: &str) -> crate::Result<Vec<u8>> {
    let bytes = STANDARD
        .decode(text)
        .map_err(|_| "Invalid Ed25519 release signature.")?;
    if bytes.len() != 64 || STANDARD.encode(&bytes) != text {
        return Err("Invalid Ed25519 release signature.".into());
    }
    Ok(bytes)
}
fn manifest(release: &mut Release, data: &[u8]) -> crate::Result<()> {
    let doc: serde_json::Value = serde_json::from_slice(data)?;
    // Older official releases shipped a signatures-only update.json. The release
    // page and all installer URLs are derived from the pinned GitHub tag.
    let bad_address = doc.get("url").is_some_and(|value| {
        !value
            .as_str()
            .and_then(|s| Url::parse(s).ok())
            .is_some_and(|s| allowed(&s, false))
    });
    if data.len() > MAX_MANIFEST || doc["version"].as_str() != Some(&release.version) || bad_address
    {
        return Err("The update manifest does not match the release.".into());
    }
    if let Some(value) = doc.get("signatures") {
        let values: BTreeMap<String, String> = serde_json::from_value(value.clone())?;
        for value in values.values() {
            decode_signature(value)?;
        }
        release.github_signatures = Some(values);
    }
    Ok(())
}
fn attach_manifest(mut release: Release) -> crate::Result<Release> {
    if release
        .github_assets
        .iter()
        .flatten()
        .any(|a| a.name == "update.json")
    {
        let data = asset_bytes(&release, lookup(&release, "update.json", MAX_MANIFEST)?)?;
        manifest(&mut release, &data)?;
    }
    Ok(release)
}
pub fn check(address: &str, current: &str) -> crate::Result<Option<Release>> {
    let installed = version(current)?;
    if address == LATEST {
        let release = github(&download(LATEST, 1_000_000, true)?)?;
        if let Some(release) = release
            && version(&release.version)? > installed
        {
            return Ok(Some(attach_manifest(release)?));
        }
        Ok(None)
    } else {
        let feed: Feed = serde_json::from_slice(&download(address, MAX_MANIFEST, false)?)?;
        if !allowed(&Url::parse(&feed.url)?, false) {
            return Err("Invalid update download URL.".into());
        }
        Ok((version(&feed.version)? > installed).then_some(Release {
            version: feed.version,
            url: feed.url,
            notes: feed.notes,
            github_assets: None,
            github_signatures: None,
        }))
    }
}
fn archive(release: &Release, name: &str) -> crate::Result<Vec<u8>> {
    // Restrict names before interpolating either the archive or its legacy signature in a URL.
    if name.len() > 120
        || !name.ends_with(".zip")
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
    {
        return Err("Invalid archive name.".into());
    }
    let asset = lookup(release, name, MAX_ARCHIVE)?;
    let signature = asset_signature(release, name)?;
    let payload = asset_bytes(release, asset)?;
    verify(&STANDARD.decode(PUBLIC_KEY)?, &signature, &payload)?;
    Ok(payload)
}
fn asset_signature(release: &Release, name: &str) -> crate::Result<Vec<u8>> {
    if let Some(encoded) = release
        .github_signatures
        .as_ref()
        .and_then(|items| items.get(name))
    {
        decode_signature(encoded)
    } else {
        let bytes = asset_bytes(release, lookup(release, &format!("{name}.sig"), 512)?)?;
        decode_signature(std::str::from_utf8(&bytes)?.trim())
    }
}
/// Fetch only the current signed release's platform worker for an explicitly requested SSH host.
pub(crate) fn peer_binary(variant: &str, path: &Path) -> crate::Result<()> {
    if !matches!(
        variant,
        "macos-arm64" | "linux-arm64" | "linux-x64" | "windows-arm64" | "windows-x64"
    ) {
        return Err("Unsupported remote worker architecture.".into());
    }
    let tag = env!("CARGO_PKG_VERSION");
    let release = github(&download(&format!("{API}/tags/v{tag}"), 1_000_000, true)?)?
        .filter(|r| r.version == tag)
        .ok_or("Remote worker release version mismatch.")?;
    let release = attach_manifest(release)?;
    let preferred = format!("All-Token-Usage-terminal-{variant}.zip");
    let name = [
        preferred.as_str(),
        if variant == "macos-arm64" {
            "All-Token-Usage-terminal-macOS-arm64.zip"
        } else {
            ""
        },
        "All-Token-Usage-server.zip",
    ]
    .into_iter()
    .find(|name| lookup(&release, name, MAX_ARCHIVE).is_ok())
    .ok_or("No matching signed worker archive is available.")?;
    let bytes = archive(&release, name)?;
    let mut archive = zip::ZipArchive::new(io::Cursor::new(bytes.as_slice()))?;
    let exe = if variant.starts_with("windows-") {
        "token-usage.exe"
    } else {
        "token-usage"
    };
    let mut candidates = vec![
        format!("All-Token-Usage-server/bin/{variant}/{exe}"),
        format!("Clis-Token-Usage-server/bin/{variant}/{exe}"),
    ];
    if name == "All-Token-Usage-terminal-macOS-arm64.zip" {
        candidates.push("token-usage".into());
    }
    let known: Vec<_> = candidates
        .iter()
        .filter(|s| archive.index_for_name(s).is_some())
        .collect();
    let [member] = known.as_slice() else {
        return Err("The signed archive lacks a unique worker for this platform.".into());
    };
    let parent = path.parent().ok_or("Missing worker directory.")?;
    std::fs::create_dir_all(parent)?;
    let stage = tempfile::tempdir_in(parent)?;
    let file = stage.path().join(exe);
    portable::extract(&mut archive, member, &file, 100_000_000)?;
    match std::fs::hard_link(&file, path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists && path.is_file() => Ok(()),
        Err(e) => Err(e.into()),
    }
}
fn verify(key: &[u8], sig: &[u8], payload: &[u8]) -> crate::Result<()> {
    signature::UnparsedPublicKey::new(&signature::ED25519, key)
        .verify(payload, sig)
        .map_err(|_| "The signed archive could not be authenticated.".into())
}
pub fn command(args: &[OsString]) -> crate::Result<()> {
    let text = |i: usize| {
        args.get(i)
            .and_then(|s| s.to_str())
            .ok_or("Invalid release command.")
    };
    match text(0)? {
        "desktop" if args.len() == 3 => {
            let name = text(2)?;
            if name != "none" && !desktop::valid_name(name) {
                return Err("Invalid desktop installer name.".into());
            }
            let release = check(LATEST, text(1)?)?;
            crate::write_json(
                io::stdout().lock(),
                &release.as_ref().map(|r| desktop::summary(r, name)),
            )?;
        }
        "install-command" if args.len() == 1 => {
            install::command(serde_json::from_reader(io::stdin().lock())?)?;
        }
        "check" if args.len() == 2 => {
            let feed: Option<String> = serde_json::from_reader(io::stdin().lock())?;
            crate::write_json(
                io::stdout().lock(),
                &check(feed.as_deref().unwrap_or(LATEST), text(1)?)?,
            )?;
        }
        "archive" if args.len() == 4 => {
            let tag = text(1)?;
            version(tag)?;
            let release = github(&download(&format!("{API}/tags/v{tag}"), 1_000_000, true)?)?
                .filter(|r| r.version == tag)
                .ok_or("Release tag mismatch.")?;
            let release = attach_manifest(release)?;
            let name = text(2)?;
            let path = Path::new(&args[3]);
            if desktop::valid_name(name) {
                desktop::stage(&release, name, path)?;
            } else {
                let data = archive(&release, name)?;
                let mut file = tempfile::NamedTempFile::new_in(
                    path.parent().ok_or("Invalid archive destination.")?,
                )?;
                file.write_all(&data)?;
                file.flush()?;
                file.persist_noclobber(path)?;
            }
        }
        _ => return Err("Unknown release action.".into()),
    }
    Ok(())
}
pub fn cli(root: &Path, args: &[OsString], chinese: bool) -> crate::Result<()> {
    let json = args.iter().any(|a| a == "--json");
    let actions: Vec<_> = args.iter().filter(|a| *a != "--json").collect();
    let install = match actions.as_slice() {
        [] => false,
        [a] if *a == "check" => false,
        [a] if *a == "install" => true,
        _ => return Err("Usage: token-usage updates [check|install] [--json]".into()),
    };
    let config = crate::store::read::<serde_json::Value>(root, "settings.json")?;
    let address = if install {
        LATEST
    } else {
        config
            .get("updateManifestURL")
            .and_then(|s| s.as_str())
            .unwrap_or(LATEST)
    };
    let result = check(address, env!("CARGO_PKG_VERSION"))?;
    if let Some(release) = &result
        && install
    {
        portable::install(release)?;
    }
    if json {
        crate::write_json(
            io::stdout().lock(),
            &result
                .as_ref()
                .map(|r| serde_json::json!({"version":r.version,"url":r.url,"notes":r.notes})),
        )?;
    } else if let Some(release) = result {
        println!(
            "{} {}{}",
            if install {
                if chinese {
                    "已安装版本"
                } else {
                    "Installed version"
                }
            } else if chinese {
                "发现新版本"
            } else {
                "Update available"
            },
            release.version,
            if install {
                String::new()
            } else {
                format!(" · {}", release.url)
            }
        );
    } else {
        println!(
            "{}",
            if chinese {
                "当前已是最新版本。"
            } else {
                "You're using the latest version."
            }
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::KeyPair;
    use serde_json::json;
    fn asset(name: &str, bytes: &[u8]) -> Asset {
        Asset {
            name: name.to_owned(),
            size: bytes.len(),
            digest: Some(format!("sha256:{}", digest_hex(bytes))),
            state: "uploaded".into(),
        }
    }
    fn doc(tag: &str, assets: &[Asset]) -> serde_json::Value {
        json!({"tag_name":tag,"draft":false,"prerelease":false,"body":"notes","assets":assets})
    }
    fn parse(doc: &serde_json::Value) -> crate::Result<Option<Release>> {
        github(&serde_json::to_vec(doc)?)
    }
    #[test]
    fn version_and_redirect_boundaries() {
        assert!(version("1.10.0").unwrap() > version("1.2.9").unwrap());
        for text in ["1.2", "1.2.3.4", "01.2.3", "1.+2.3", "v1.2.3", "1.2.x", ""] {
            assert!(version(text).is_err());
        }
        for url in [
            "https://github.com/untrusted-file",
            "https://objects.githubusercontent.com/",
        ] {
            assert!(allowed(&Url::parse(url).unwrap(), true));
        }
        for address in [
            "http://github.com/",
            "https://github.com:444/",
            "https://github.com.attacker.example/",
            "https://name@github.com/",
            "https://name:secret@github.com/",
        ] {
            assert!(!allowed(&Url::parse(address).unwrap(), true));
        }
    }
    #[test]
    fn release_and_manifest_validation() {
        let encoded = STANDARD.encode([5; 64]);
        let contents=serde_json::to_vec(&json!({"version":"2.0.0","url":"https://example.org","signatures":{"archive.zip":encoded}})).unwrap();
        let meta = asset("update.json", &contents);
        let mut release = parse(&doc("v2.0.0", std::slice::from_ref(&meta)))
            .unwrap()
            .unwrap();
        assert_eq!(
            release.url,
            "https://github.com/ReFac/All-Token-Usage/releases/tag/v2.0.0"
        );
        let manifest_asset = lookup(&release, "update.json", MAX_MANIFEST).unwrap();
        verify_digest(manifest_asset, &contents).unwrap();
        assert!(verify_digest(manifest_asset, &[0]).is_err());
        assert!(verify_digest(manifest_asset, &vec![0; contents.len()]).is_err());
        manifest(&mut release, &contents).unwrap();
        assert_eq!(release.github_signatures.unwrap()["archive.zip"], encoded);
        let mut duplicate = parse(&doc("v1.0.0", &[meta.clone(), meta.clone()]))
            .unwrap()
            .unwrap();
        assert!(lookup(&duplicate, "update.json", MAX_MANIFEST).is_err());
        for bad in [
            Asset {
                size: MAX_MANIFEST + 1,
                ..meta.clone()
            },
            Asset {
                digest: None,
                ..meta.clone()
            },
            Asset { size: 0, ..meta },
        ] {
            duplicate.github_assets = Some(vec![bad]);
            assert!(lookup(&duplicate, "update.json", MAX_MANIFEST).is_err());
        }
        assert!(manifest(&mut duplicate, &contents).is_err());
        duplicate.version = "2.0.0".into();
        assert!(manifest(&mut duplicate, &vec![b' '; MAX_MANIFEST + 1]).is_err());
        for bad in [json!(null), json!({"a.zip":"invalid"}), json!(false)] {
            let data =
                json!({"version":"2.0.0","url":"https://example.org","signatures":bad}).to_string();
            assert!(manifest(&mut duplicate, data.as_bytes()).is_err());
        }
        manifest(
            &mut duplicate,
            br#"{"version":"2.0.0","url":"https://example.org"}"#,
        )
        .unwrap();
        manifest(
            &mut duplicate,
            &serde_json::to_vec(&json!({"version":"2.0.0","signatures":{"archive.zip":encoded}}))
                .unwrap(),
        )
        .unwrap();
        assert!(
            manifest(
                &mut duplicate,
                br#"{"version":"2.0.0","url":"file:///tmp/test"}"#
            )
            .is_err()
        );
        for key in ["draft", "prerelease"] {
            let mut info = doc("v2.0.0", &[]);
            info[key] = json!(true);
            assert!(parse(&info).unwrap().is_none());
        }
        assert!(parse(&doc("nightly", &[])).unwrap().is_none());
        assert!(parse(&doc("v1.0.na", &[])).is_err());
    }
    #[test]
    fn ed25519_authenticates_the_exact_archive() {
        let pair = signature::Ed25519KeyPair::from_seed_unchecked(&[7; 32]).unwrap();
        let data = b"archive";
        let signed = pair.sign(data);
        let encoded = STANDARD.encode(signed.as_ref());
        let bytes = decode_signature(&encoded).unwrap();
        verify(pair.public_key().as_ref(), &bytes, data).unwrap();
        assert!(verify(pair.public_key().as_ref(), &bytes, b"modified").is_err());
        assert!(decode_signature(&format!("{encoded}=")).is_err());
        assert!(decode_signature(&encoded[..87]).is_err());
    }
}
