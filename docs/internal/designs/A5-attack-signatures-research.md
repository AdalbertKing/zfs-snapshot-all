# Attack signatures for a snapshot-metadata growth guard: research (2026-12-16)

Owner 2026-12-16: "Zbadaj fora i bazę wiedzy, może sygnatury ataków są do wzięcia z internetu
i może drogą jest nauczyć strażnika rozpoznawania ich, obok rozpoznawania znanych wykluczeń".
Research only: nothing here is built or decided. Written by a research agent from the sources
below; the session checked the claims about this repository's code, not each source.

Method: web search + page fetch. Every CONFIRMED item cites a URL that was fetched or returned by search in this session.
Items marked UNCONFIRMED are inference or were not verifiable. Nothing here was run on any host.

## 1. Vendor storage-level detection

### NetApp ONTAP Autonomous Ransomware Protection (ARP)
CONFIRMED (kb.netapp.com ARP KB [1], search summary of docs.netapp.com [2]; docs.netapp.com itself returned 403 to fetch):
- Signals: data entropy, file-extension changes (never-seen-before extension), file IOPS / surge of create/rename/delete/high-entropy writes against a learned baseline.
- Learning mode builds the baseline; the ARP docs say IOPS surge detection may fail if learning is shorter than 30 days [2] (search-result summary, not read on the page).
- Thresholds ARE published in the KB [1]: attack probability none/low/moderate; moderate when more than 20 files with the same new extension (default changed to 5 from ONTAP 9.16.1); 9.11.1+ extension-only detection within 24 h, entropy not checked by default; surge default = +100% over baseline (example 8% -> 16% high-entropy write rate); baseline refreshed about every 20 min; snapshots `anti-ransomware-backup` (entropy) and `...-for-surge`, kept 5 days.
- The entropy cutoff for "high" is NOT published [1].
- SAN (block) volumes: ARP/AI in 9.17.1 detects at volume level using data entropy only [2][3].
- Licence/availability: part of ONTAP (proprietary, not downloadable as a model).
UNCONFIRMED: whether ARP/AI model internals are published; I did not read [3].

### Veeam Backup & Replication
CONFIRMED (search summaries of helpcenter.veeam.com [4] and Veeam blog [5]; the Inline Scan help page itself was fetched but the tool returned only navigation, so details are from search result text):
- Inline entropy analysis on backup data blocks: looks for encryption, ransom notes, onion links; off by default; sensitivity setting; documented false positives: Linux packages with LZMA, EFS-encrypted files, some ISOs.
- File system activity analysis: known suspicious files/extensions (list "SuspiciousFiles.xml", downloaded daily from the Veeam update server, "over 4,000 indicators"), deleted files, extension changes, uses guest indexing.
- Thresholds: not found published. Licence: commercial; list downloaded only by the product.

### Cohesity / Rubrik
CONFIRMED (vendor pages via search [6][7]; vendor claims):
- Cohesity: detects data becoming less compressible (entropy) per backup; ML needs a baseline of at least 15 valid historical records; older page says anomaly needed to be large (about 250 MB or more).
- NetBackup (Cohesity docs): inline analysis of entropy plus file attributes (size, extension, permissions, access/modified/change times) [8].
- Rubrik: behavioural extension analysis (new extension + mass additions + high entropy) with per-customer baseline [9].
- Thresholds/models not published. Proprietary.

### Dell CyberSense
CONFIRMED only: scans backup data in the vault, tracks file changes over time, alerts [10] (Dell marketing/briefs). Method and thresholds not found; the "99.99%" figure I could not verify. Proprietary.

### Synology / QNAP / TrueNAS
- Synology: Active Insight (cloud monitoring) watches file access patterns/modification rates, can trigger an immutable snapshot; ActiveProtect AI anomaly detection marked "coming soon" [11] (vendor blog, search summary).
- QNAP: Security Center monitors abnormal mass file modification; QNAP reference article says entropy spike plus high-frequency writes can trigger immutable snapshots [12] (marketing/reference article).
- TrueNAS: nothing found on ransomware detection. UNCONFIRMED whether anything exists.

### Microsoft Defender Controlled Folder Access (CFA)
CONFIRMED (learn.microsoft.com, fetched [13][14]):
- Allows only trusted apps (reputation/prevalence) to change files in protected folders; modes: Disabled (default), Block, Audit, plus disk-sector modes.
- Events in log `Microsoft-Windows-Windows Defender/Operational`: 1123 blocked, 1124 audited, 1127/1128 sector-write blocked/audited, 5007 settings changed [14].
- Defender AV events 1116 (malware detected), 1117 (action taken), 1015 (suspicious behaviour), 5001 (real-time protection disabled), 5007 (config changed) are documented in the same log [15].
- CFA is OFF by default [13], so absence of 1123/1124 means nothing unless CFA is on. CFA does not exist on Linux/macOS.
- Network shares can be protected; MS warns of performance cost on shared folders [13].

Take-away (CONFIRMED pattern across vendors): all use entropy and/or new-extension and/or rate-vs-learned-baseline; none publish a transferable model. Only NetApp publishes numeric defaults, and those are for file-level NAS events, not block metadata.

## 2. Academic work (block / filesystem level)

- SSD-Insider (Baek et al.): six features from block I/O request headers only (address, size, type; no payload); overwrite-type features; reported 0% FRR/FAR in most scenarios, 5% FAR when heavy benign overwriting resembles ransomware wiping [16] (search summary of abstract; paper not fully read).
- arXiv 2412.21084 (fetched [17]): 82 features per window of seconds: entropy (incl. histograms), LBA, transfer size, rewrite entropy, compressibility. Benign sets: file conversions, compression, sysbench OLTP on MySQL/PostgreSQL. Reported: prior detector (Hirano et al.) had FPR 4.83% (BZ2), 39.44% (MySQL), 93.33% (PostgreSQL); the new feature set median FPR 0.3% in their setup. Generalisation is poor: PostgreSQL FPR up to 30.89% (EXT4) and 55.21% (XFS); qcow2 (copy-on-write) traces gave 43.63% FPR until trained on them; LUKS-trained models failed on unencrypted data. Lockbit hardest (19.0% FNR).
  Relevance: databases and copy-on-write images are exactly the benign workloads that look like attacks; models must be per-workload.
- ShieldFS (Continella et al.): per-process IRP features: write entropy, read/write/listing frequencies, per-file write dispersion, fraction of files renamed; trained on 2,245 apps (1.7 billion IRPs), tested on 688 ransomware samples; per-machine adaptive model to limit FPs [18]. Needs file/process-level visibility.
- Entropy can be spoofed (Base64 step lowers entropy) [18] (as summarised from a later paper).
- NOT FOUND: FlashGuard details; any published ZFS/btrfs snapshot-pair (written-bytes / logicalreferenced) detection paper. I did not find one; its absence in my searches is not proof none exists.

## 3. Public signature / IOC sets

| Set | What | Licence | Cadence | Usable via guest Get-WinEvent read-only? |
|---|---|---|---|---|
| SigmaHQ rules | >3000 rules, folders rules/, rules-emerging-threats/, rules-threat-hunting/ etc. [19] | Detection Rule License (DRL) 1.1: use incl. commercial allowed, must keep rule author attribution [19][20] | "regular basis", no schedule stated [19] | Only for log sources actually present (see below) |
| Sigma `proc_creation_win_susp_shadow_copies_deletion.yml` | vssadmin/wmic/diskshadow/powershell with `shadow`+`delete`; `wbadmin delete catalog quiet`; `vssadmin resize shadowstorage unbounded/MaxSize`; level high; FP: admin deleting shadow copies [21] | DRL 1.1 | - | Needs process-creation log with command line |
| MITRE ATT&CK T1490 | vssadmin, wbadmin, bcdedit, WMIC, REAgentC, diskshadow command examples [22] | Terms of Use not shown on the fetched page (copyright MITRE); licence UNCONFIRMED | versioned releases (UNCONFIRMED cadence) | Knowledge base only |
| Sigma bcdedit rules | `proc_creation_win_bcdedit_boot_conf_tamper.yml`, `..._susp_execution.yml` exist [23] (directory listing) | DRL 1.1 | - | same as above |
| FSRM extension lists (Experiant fsrm.experiant.ca; CryptoBlocker) | extension lists for FSRM file screens | Lists: no licence found; scripts e.g. FSRM-ANTICRYPTO GPL-3.0 [24] | Experiant list reportedly not updated since 2022-11-23 (GitHub issue report) [24] | File-name based; needs file listing, not event log |
| YARA: Neo23x0 signature-base | signatures + IOCs | DRL 1.1 except rules with their own licence in metadata [25] | UNCONFIRMED | Needs file/memory contents |
| YARA: ReversingLabs, Rapid7-Labs | ransomware rules | MIT (per search result) [25] | UNCONFIRMED | Needs file contents |
| Elastic prebuilt rules | VSS delete via vssadmin etc. | Elastic License v2 (not open source) [26] | per release | Not recommended (licence) |

Windows event IDs (CONFIRMED):
- Security 1102 "audit log was cleared"; also emitted by other components (AD FS) causing FPs [27].
- Defender 1116/1117/1015/5001/5007, CFA 1123/1124 [14][15].
- Security 4688 carries the command line ONLY if both "Audit Process Creation" and "Include command line in process creation events" are enabled; both default to not configured [28]. So Sigma process_creation rules do NOT work on a default Windows VM through Get-WinEvent. Sysmon Event 1 is the usual alternative but is a separate install (UNCONFIRMED here; not fetched).
- System log event 104 (log cleared): only seen as mentioned by Splunk; Microsoft doc not found [29].
- Event 4663 (object access) requires SACLs / object-access auditing; not verified in this research, treat as UNCONFIRMED availability and likely very high volume.

## 4. Assessment

### What the guard can use with snapshot metadata only (no content)
Inference (UNCONFIRMED as a tested design; grounded in the confirmed vendor/paper patterns):
1. Compressibility collapse: `compressratio` falling together with high `written`. Confirmed as a signal class by Cohesity ("less compressible than before") [6] and by [17] (compressibility feature). The guard does NOT read `compressratio` today (checked in `hostscripts/growth-guard.sh`, 2026-12-16): a candidate feature, not an existing one.
2. Rewrite vs new data: `logicalreferenced` roughly flat while `written` is large = rewritten blocks (SSD-Insider overwrite class [16]; [17] "rewrite entropy"). The guard already has this.
3. Learned per-dataset baseline: median rate per dataset (NetApp surge = multiple of learned baseline [1]; ShieldFS per-machine adaptation [18]). The guard already has the median rate. The NetApp default of +100% is a published number for NAS write-rate surge, but it is not validated for ZFS `written`; do not copy it as a threshold without measuring on the fleet.
4. Duration/shape: a cascade across consecutive pairs and across many datasets/VMs on one host at once (UNCONFIRMED inference; no source found that tests it).
Not usable from metadata: file extensions, ransom notes, per-file entropy, deleted-file counts (Veeam/NetApp/Rubrik extension signals).

### What needs content or a mounted snapshot
- Extension / ransom-note name lists (FSRM, Veeam SuspiciousFiles.xml-style): need a directory listing of a mounted snapshot or the guest filesystem. Possible read-only via a clone/mount or guest agent file listing, but this crosses the guard's current "metadata only" boundary (design decision for the Owner).
- YARA: needs file contents or memory; out of scope for the guard.
- Entropy of blocks: needs reading zvol blocks (read-only possible from a snapshot, but cost scales with data).

### What needs the guest (read-only Get-WinEvent)
Feasible and cheap, but coverage depends on guest audit configuration:
- Security 1102 and System 104 (log cleared): works on default config for 1102 (documented [27]); 104 unconfirmed.
- Defender 1116/1117/1015 (detections), 5001/5007 (protection disabled/config changed): Defender must be the active AV [15]. Silent if a third-party AV is used.
- CFA 1123/1124: only if CFA is enabled (off by default) [13][14].
- Shadow-copy deletion command lines (Sigma rule [21], T1490 [22]): only if 4688 with command line is enabled, or Sysmon; default OFF [28]. Without it the guard sees nothing: absence of events proves nothing.
These events are corroboration for an already-unusual growth cascade, not a standalone trigger.

### False-positive risks (CONFIRMED where cited, otherwise inference)
- Databases and COW images look like ransomware at block level (FPR up to 55% in one study [17]); a per-dataset baseline is essential. The guard's median-rate approach is aligned with that.
- Benign compressed/encrypted data (EFS, LZMA packages, ISOs: Veeam [4]); LUKS/BitLocker guests flatten compressratio permanently (confirmed that encryption confuses models [17]).
- Admin deleting shadow copies is a documented FP for the Sigma rule [21]; 1102 also fires from AD FS [27]; Defender 1116 also fires for PUA/test files (inference).
- FSRM community lists reportedly blocked ordinary extensions (doc, txt, xlsx) in user reports [24]; stale list since 2022.
- Windows Update and similar "known causes" must stay as exclusions; an attack signature must not be suppressed by a known-cause exclusion if the guest shows 1102/1116/log clearing in the same window (design suggestion, inference).

### Answer to the Owner's question
- Are published signature sets available? Yes for guest-side behaviour (Sigma DRL 1.1, ATT&CK T1490) and file names (FSRM lists, stale). No transferable numeric models for snapshot-pair metadata were found; only NetApp publishes numeric defaults, for a different data type.
- Recommendation (inference): keep the metadata cascade as the trigger; add an OPTIONAL guest corroboration check with a small fixed set of event IDs (1102, Defender 1116/1117/5001/5007, optionally CFA 1123), recorded as evidence and as an "attack hint" that overrides known-cause suppression. Do not import Sigma process-creation rules unless command-line auditing is confirmed on the guest. Do not import extension lists without a content-access decision. Any threshold must be measured on the Owner's fleet data; none of the numbers above are validated for ZFS.

## Sources
[1] https://kb.netapp.com/on-prem/ontap/Ontap_OS/OS-KBs/Understanding_ARP_snapshot_protection_and_attack_detection
[2] https://docs.netapp.com/us-en/ontap/anti-ransomware/learn-about-arp.html (fetch 403; used search summary)
[3] https://community.netapp.com/t5/Tech-ONTAP-Blogs/Introducing-Autonomous-Ransomware-Protection-Powered-by-AI-in-NetApp-ONTAP-9-17/ba-p/464190 (search summary only)
[4] https://helpcenter.veeam.com/docs/vbr/userguide/malware_detection_data_blocks.html (page text not obtained; search summary)
[5] https://veeam.com/blog/veeam-malware-detection-scan-workloads.html (search summary)
[6] https://www.cohesity.com/blogs/cohesity-ransomware-detection-machine-learning-models/
[7] https://docs.cohesity.com/docs/technicalguides/Content/ExternalFiles/TechGuides/Cohesity-White-Paper-Accelerate-Anomaly-Detection-with-Cohesity.pdf
[8] https://docs.cohesity.com/docs/netbackup/11.2/21733320-172136946-0/v162460134-172136946
[9] https://www.rubrik.com/blog/technology/25/12/rubrik-anomaly-detection-adds-behavioral-analysis-to-dynamically-identify-ransomware-extensions
[10] https://www.delltechnologies.com/asset/en-pk/products/data-protection/industry-market/cybersense-for-dell-powerprotect-cyber-recovery-whitepaper.pdf (search summary)
[11] https://blog.synology.com/?p=15430 and https://blog.synology.com/?p=18097
[12] https://www.qnap.com/en-uk/reference/how-data-is-protected-by-snapshots-and-resists-ransomware
[13] https://learn.microsoft.com/en-us/defender-endpoint/controlled-folders (canonical: controlled-folder-access-overview)
[14] https://learn.microsoft.com/en-us/defender-endpoint/controlled-folder-access-monitor
[15] https://learn.microsoft.com/en-us/defender-endpoint/troubleshoot-microsoft-defender-antivirus
[16] https://par.nsf.gov/servlets/purl/10084234 (SSD-Insider; search summary)
[17] https://arxiv.org/html/2412.21084v1
[18] https://re.public.polimi.it/bitstream/11311/1006825/2/continella-shieldfs-2016.pdf ; https://arxiv.org/pdf/2005.05571 (search summaries)
[19] https://github.com/SigmaHQ/sigma
[20] https://github.com/SigmaHQ/Detection-Rule-License (search summary)
[21] https://github.com/SigmaHQ/sigma/blob/master/rules/windows/process_creation/proc_creation_win_susp_shadow_copies_deletion.yml
[22] https://attack.mitre.org/techniques/T1490/
[23] https://github.com/SigmaHQ/sigma/tree/master/rules/windows/process_creation
[24] https://www.github.com/nexxai/CryptoBlocker ; https://www.github.com/davidande/FSRM-ANTICRYPTO ; https://www.github.com/nexxai/CryptoBlocker/issues/101 (search summaries)
[25] https://github.com/Neo23x0/protections-artifacts/blob/main/yara/README.md ; https://github.com/dbarzin/signature-base ; https://awesome.ecosyste.ms/projects/github.com%2Freversinglabs%2Freversinglabs-yara-rules (search summaries)
[26] https://www.elastic.co/guide/en/security/current/volume-shadow-copy-deleted-or-resized-via-vssadmin.html
[27] https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/auditing/event-1102 ; https://support.quest.com/change-auditor/kb/4243650/4243650
[28] https://learn.microsoft.com/en-us/windows-server/identity/ad-ds/manage/component-updates/command-line-process-auditing
[29] https://research.splunk.com/endpoint/ad517544-aff9-4c96-bd99-d6eb43bfbb6a/ (search summary)
Fetch failures: docs.netapp.com (403); raw.githubusercontent.com Sigma LICENSE path and a guessed vssadmin rule filename (404); LICENSE.Detection.Rules.md (404).
