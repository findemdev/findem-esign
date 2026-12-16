# Import historical DocuSign contracts

Open **Findem Sign → Signed contracts → Import contracts** as a Studio workspace owner or administrator. Confirm the workspace name. The archive is separate from templates and new signature requests.

## Connect once and review owners

1. Choose **Connect DocuSign**. Sign in with a user who can see the signed contracts you need. Select the DocuSign account and the earliest completion date in UTC. The default starts January 1, 2000. Repeat for additional accounts.
2. Choose **Find completed envelopes**. Sign scans the selected date range in the background. It only sees completed envelopes visible to the connected user. Compare the count and the date range with your source before importing. The import uses a fixed end time and does not sync later completions.
3. Review ownership grouped by original sender. Download the preview CSV to check all envelope IDs and proposed owners. Expand the fallback owner to change it, or confirm the suggested assignments. **Import** starts the downloads. You may close the tab. Reopen **Signed contracts** to see progress, reconnect the same account if asked, or retry the failed envelopes. No new signature requests or emails go out.
4. Download the CSV report to reconcile envelope IDs, owners, skipped duplicates and failures. Envelope IDs are unique within a Studio workspace. A later direct import skips IDs already in that workspace and keeps any ownership changes.

## Upload a single ZIP instead

If you already have an export, use **Choose your export ZIP** and **Preview import**. Sign automatically handles batching. Keep the tab open during the upload. If interrupted, select the same unchanged file and fallback owner to continue. Once the progress screen appears, you can leave and reopen the import from **Signed contracts**. Small files can go directly to a detailed preview.

Export completed envelopes with their original signed PDFs, certificates of completion, and envelope metadata. For each envelope include the sender's email, completion timestamp with time zone, subject, envelope ID and available signer names, emails and signing times. The [DocuSign export guide](https://support.docusign.com/s/document-item?bundleId=oyh1657217277873&language=en_US&topicId=opp1724340419605.html) describes configuring an export. A Retrieve export may need its column names, paths or dates adjusted to match this layout.

Choose **Download the CSV template** on the import page. Put the UTF-8 `index.csv` at the ZIP root. A single ZIP can contain up to 50,000 envelopes, 150,000 index rows and 200,000 entries. Allow up to 20 GB each for the compressed and expanded export, 32 MB for the index and 100 MB for each envelope including its certificate.

```csv
envelope_id,subject,status,sender_email,completed_at,signers,document,certificate
order-1,Service agreement,completed,sender@example.test,2026-01-08T17:30:00Z,Alex Example <alex@example.test>,,
order-2,Renewal,completed,,2026-03-01T12:15:00-08:00,Sam Example <sam@example.test>,renewal.pdf,receipt.pdf
```

```text
index.csv
order-1/
  Agreement.pdf
  Terms.pdf
  Summary.pdf
renewal.pdf
receipt.pdf
```

Use one folder named for each envelope ID, with all its PDFs and a separate certificate named `Summary.pdf`, `Certificate.pdf` or `Certificate of Completion.pdf`. Alternatively, specify ZIP-relative paths in the document and certificate columns. Repeat the same envelope details for additional documents or signer rows. Individual signer columns `signer_name`, `signer_email` and `signed_at` are also accepted. Keep envelope IDs unique across the workspace. Leave the sender field blank when unavailable. Keep drafts and requests awaiting signatures separate.

## Review and access

- The original sender's email must match exactly one active Studio member, ignoring case and surrounding spaces. Recipients never receive access merely for signing. A first visit to Sign is unnecessary for assignment.
- The first import defaults unmatched contracts to the active Studio primary owner, including when another administrator runs it. If the directory has no unique active primary owner, the signed-in administrator is suggested. The first successful batch sets the default shown for future batches. Check this address in every preview.
- ZIP imports skip identical envelopes, including after reassignment. Conflicting copies, missing certificates and unrelated files block ZIP validation. Correct the ZIP and retry. For a direct import, check the failed rows and retry unfinished envelopes. Successfully imported records remain available.
- Confirm to grant access. The Studio member list is valid for 15 minutes. If prompted, refresh members through Studio and reopen the same wizard. Inactive unfinished wizards expire after 24 hours. Small ZIP previews expire after 30 minutes.
- Search by envelope ID, subject, signer, sender or owner. Filter **Unmatched senders**, select individual records or a page, choose a new owner, review and confirm. To move all unmatched contracts for a former employee, expand **Reassign all unmatched contracts from one sender** and choose the sender and new owner. This includes every page in the workspace, even outside the current search. A blank sender needs individual or page selection. A transfer changes access for the whole envelope including attachments. The owner and workspace administrators can download originals. Administrators can inspect assignment history and reverse a transfer by assigning the previous owner again.
- Reconcile every completed envelope ID and its original PDFs and certificate against the source export before retiring the source. The importer validates file readability and checksums. It relies on the export for completion status and signer identity. It does not independently authenticate the original signatures.

## Release dependencies

Apply both Sign migrations and release the web and Sidekiq processes together. Deploy Studio’s contract directory hand-off in firstcut. The existing Studio entry URL, platform signing configuration, private attachment storage, Active Record Encryption and Redis are required. Studio sends a short-lived member list server-to-server only for an administrator opening the contracts area. If unavailable, Sign still allows access to existing records and blocks ownership changes.

For a workspace connection, open **Settings → Signing → DocuSign import**. Use a [production integration](https://developers.docusign.com/platform/configure-app) with confidential authorization code grant and PKCE. Register the exact HTTPS callback displayed there. Verify that the server's `HOST` is the public Sign hostname on both web and worker processes. Enter the integration key and secret only in the settings form. They are encrypted for that workspace. Saving the app does not grant access to any DocuSign account. Choose **Go to import wizard → Connect DocuSign** and authorize the account. Compare the inventory and a sample of PDFs and certificates with the source before importing the backlog. Replacing or removing the app invalidates the previous setup for future requests. Reauthorize unfinished imports with the same source account.

For a server-managed connection shared across workspaces, register a confidential DocuSign integration using the [authorization code flow](https://developers.docusign.com/platform/auth/confidential-authcode-get-token/). Register the exact HTTPS Sign callback URL ending in `/contracts/imports/callback`. Set `DOCUSIGN_CLIENT_ID`, `DOCUSIGN_CLIENT_SECRET` and `DOCUSIGN_REDIRECT_URI` through the deployment secret manager for web and workers. Set `DOCUSIGN_SANDBOX=true` for the developer environment only. A complete server configuration takes precedence over workspace settings. With no integration configured the ZIP path remains available. Exclude authorization query strings and response headers from infrastructure logs.

The app requests the signature scope, uses PKCE, stores the connection encrypted for this import and clears it on completion, disposal or expiry. Only OAuth token exchanges use POST against DocuSign. The worker reads the [envelope inventory](https://developers.docusign.com/docs/esign-rest-api/reference/envelopes/envelopes/liststatuschanges/) in pages of 100 and [downloads each envelope archive](https://developers.docusign.com/docs/esign-rest-api/how-to/download-envelope-documents/) after confirmation. Publishing uses groups of 20 with per-envelope checkpoints. An envelope must have readable signed PDFs and a recognizable separate certificate. Each envelope is limited to 100 MB compressed and expanded. Rate limits trigger a delayed retry.

Allow multipart requests slightly larger than 8 MB. Reserve temporary disk for one complete export per concurrent ZIP scan and private storage for both the upload and the staged PDFs. Before production, test the provider connection on a representative sandbox account, compare the expected sender coverage, envelope IDs and certificates, interrupt and resume an import, and verify account-level access with a non-admin. Reconcile again after the final cutover.

## Assign an owner in another organization

From the source workspace, open Signed contracts through Studio and refresh members if prompted. The Sign super admin can choose an organization they own or administer and an active member by email. The fresh Studio handoff must include the signed assignment directory. An ordinary admin keeps the existing local owner picker. When identically named organizations appear, check the organization ID.

- Before importing, expand **Assign a sender’s contracts across organizations** in Review owners. Choose the original sender, organization and member. **Update preview** changes only pending envelopes from that sender in this batch. **Restore automatic match** removes the override. Check all manual choices before approving. Automatic matching and fallback stay in the source workspace.
- After importing, select records, open an individual contract, or use **Unmatched senders** for a sender-wide reassignment. Review the destination and count, then confirm. To revoke an assignment, transfer the contracts back to a local member. Prior downloads cannot be recalled.

The source workspace retains its archive and administrator access. Only the named member in the selected destination receives read and download access there. Destination administrators have no inherited access. Each transfer records the actor, recipient and organization. The destination member must be able to open Sign through Studio. The existing Studio membership snapshot expires after 15 minutes. Refresh it before continuing a long review.
