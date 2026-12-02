//! Electron installers use the same checked metadata, hashes and pinned publisher as Terminal.
use super::*;
use serde_json::{Value, json};
const MAX_INSTALLER: usize = 350_000_000;
pub(super) fn valid_name(name: &str) -> bool {
    ["x64", "arm64"].iter().any(|arch| {
        name == format!("All-Token-Usage-windows-{arch}.exe")
            || name == format!("All-Token-Usage-ubuntu-{arch}.deb")
            || name == format!("All-Token-Usage-ubuntu-{arch}.AppImage")
    })
}
pub(super) fn summary(release: &Release, name: &str) -> Value {
    let asset = lookup(release, name, MAX_INSTALLER).ok();
    let embedded = release.github_signatures.as_ref().and_then(|s| s.get(name));
    let signature = embedded.map(|s| json!(s)).or_else(|| {
        lookup(release, &format!("{name}.sig"), 512)
            .ok()
            .map(|a| json!({"name":a.name}))
    });
    json!({"version":release.version,"url":release.url,"asset":asset.map(|a|json!({"name":a.name,"size":a.size})), "signature":signature})
}
pub(super) fn stage(release: &Release, name: &str, path: &Path) -> crate::Result<()> {
    let asset = lookup(release, name, MAX_INSTALLER)?;
    let signature = asset_signature(release, name)?;
    let mut body = response(
        &format!("{RELEASES}/download/v{}/{name}", release.version),
        asset.size,
        true,
    )?
    .into_body();
    stage_verified(
        path,
        asset,
        body.as_reader(),
        &signature,
        &STANDARD.decode(PUBLIC_KEY)?,
    )
}
fn stage_verified(
    path: &Path,
    asset: &Asset,
    reader: impl Read,
    sig: &[u8],
    key: &[u8],
) -> crate::Result<()> {
    let mut file =
        tempfile::NamedTempFile::new_in(path.parent().ok_or("Invalid installer destination.")?)?;
    let bytes = io::copy(&mut reader.take(asset.size as u64 + 1), &mut file)?;
    if bytes != asset.size as u64 {
        return Err("The installer size does not match.".into());
    }
    file.as_file().sync_all()?;
    // SAFETY: this process exclusively owns this newly created file in a private staging directory.
    // It receives no more writes while the map exists, and is only published after verification.
    let bytes = unsafe { memmap2::Mmap::map(file.as_file())? };
    verify_digest(asset, &bytes)?;
    verify(key, sig, &bytes)?;
    drop(bytes);
    file.persist_noclobber(path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::KeyPair;
    #[test]
    fn installer_is_published_only_after_verification() {
        let dir = tempfile::tempdir().unwrap();
        let name = "All-Token-Usage-windows-x64.exe";
        let path = dir.path().join(name);
        let pair = signature::Ed25519KeyPair::from_seed_unchecked(&[9; 32]).unwrap();
        let payload = b"installer";
        let sig = pair.sign(payload);
        let metadata = Asset {
            name: name.into(),
            size: payload.len(),
            state: "uploaded".into(),
            digest: Some(format!("sha256:{}", digest_hex(payload))),
        };
        for (input, signed) in [
            (&payload[..7], sig.as_ref()),
            (&payload[..], &[0; 64]),
            (&b"tampering"[..], sig.as_ref()),
        ] {
            assert!(
                stage_verified(&path, &metadata, input, signed, pair.public_key().as_ref())
                    .is_err()
            );
            assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
        }
        stage_verified(
            &path,
            &metadata,
            &payload[..],
            sig.as_ref(),
            pair.public_key().as_ref(),
        )
        .unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), payload);
        assert!(
            stage_verified(
                &path,
                &metadata,
                &payload[..],
                sig.as_ref(),
                pair.public_key().as_ref()
            )
            .is_err()
        );
        assert!(!valid_name("../installer.exe"));
        let mut release = Release {
            version: "2.0.0".into(),
            url: "https://github.com".into(),
            notes: None,
            github_assets: Some(vec![metadata.clone()]),
            github_signatures: None,
        };
        assert!(summary(&release, name)["signature"].is_null());
        release.github_assets.as_mut().unwrap().push(Asset {
            name: format!("{name}.sig"),
            ..metadata
        });
        assert_eq!(
            summary(&release, name)["signature"]["name"],
            format!("{name}.sig")
        );
        release.github_signatures = Some(BTreeMap::from([(name.into(), STANDARD.encode(sig))]));
        assert!(summary(&release, name)["signature"].is_string());
    }
}
