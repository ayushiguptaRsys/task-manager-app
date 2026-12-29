/**
 * send-cascade-email.cjs — Cascade Merge email via Azure Communication Services Email.
 *
 * Sends the workflow start/end notification directly through the ACS Email SDK
 * (@azure/communication-email), modeled on the team's email-report.js pattern:
 *  - config from ACS_EMAIL_CONNECTION_STRING + ACS_EMAIL_SENDER (or EMAIL_FROM)
 *  - styled HTML body with a status banner, conflict section, and report snippet
 *  - attachments with a safe byte budget, and a retry without attachments when
 *    ACS rejects the message for exceeding its 10 MB payload limit
 *
 * Usage:
 *   node send-cascade-email.cjs --type workflow-end --status success \
 *     --subject "Cascade Merge SUCCESS SUMMARY" --to "a@b.com;c@d.com" \
 *     --run-id 123 --run-url https://github.com/org/repo/actions/runs/123 \
 *     [--has-conflict] [--conflict-count 2] [--conflict-preview-file conflicts.txt] \
 *     [--report-snippet-file report.md] [--attach file ...] [--dry-run] [--dump-html out.html]
 *
 * Exit codes: 0 = sent (or dry-run), 2 = skipped (missing config or recipients), 1 = send failure.
 */
const fs = require('fs');
const path = require('path');

const ACS_MAX_PAYLOAD_BYTES = 10 * 1024 * 1024;
const ACS_PAYLOAD_SLACK_BYTES = 512 * 1024;
const ACS_SAFE_ATTACHMENT_BYTES = Math.floor((ACS_MAX_PAYLOAD_BYTES - ACS_PAYLOAD_SLACK_BYTES) * 0.75);

const CONTENT_TYPES = {
  '.md': 'text/markdown',
  '.log': 'text/plain',
  '.txt': 'text/plain',
  '.html': 'text/html',
  '.json': 'application/json',
};

function parseArgs(argv) {
  const args = { to: [], attach: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i];
    const next = () => {
      i += 1;
      if (i >= argv.length) {
        throw new Error(`Missing value for ${key}`);
      }
      return argv[i];
    };
    switch (key) {
      case '--type': args.type = next(); break;
      case '--status': args.status = next(); break;
      case '--subject': args.subject = next(); break;
      case '--to': args.to.push(...parseRecipients(next())); break;
      case '--run-id': args.runId = next(); break;
      case '--run-url': args.runUrl = next(); break;
      case '--has-conflict': args.hasConflict = true; break;
      case '--conflict-count': args.conflictCount = Number(next()) || 0; break;
      case '--conflict-preview-file': args.conflictPreviewFile = next(); break;
      case '--report-snippet-file': args.reportSnippetFile = next(); break;
      case '--attach': args.attach.push(next()); break;
      case '--dry-run': args.dryRun = true; break;
      case '--dump-html': args.dumpHtml = next(); break;
      default: throw new Error(`Unknown argument: ${key}`);
    }
  }
  return args;
}

function parseRecipients(raw) {
  return String(raw || '')
    .split(/[,;]/)
    .map((item) => item.trim())
    .filter(Boolean);
}

function escapeHtml(value) {
  return String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function formatRunDateTime(value) {
  const date = value instanceof Date ? value : new Date(value || Date.now());
  if (Number.isNaN(date.getTime())) {
    return '';
  }
  const timeZone = String(process.env.EMAIL_TZ || '').trim() || undefined;
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone,
    day: '2-digit',
    month: 'short',
    year: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    hour12: true,
    timeZoneName: 'short',
  }).formatToParts(date);
  const pick = (type) => {
    const part = parts.find((item) => item.type === type);
    return part ? part.value : '';
  };
  const zone = pick('timeZoneName');
  return `${pick('day')} ${pick('month')} ${pick('year')}, ${pick('hour')}:${pick('minute')} ${pick('dayPeriod').toUpperCase()}${zone ? ` ${zone}` : ''}`;
}

function resolveAcsConfig(to) {
  const connectionString = String(process.env.ACS_EMAIL_CONNECTION_STRING || '').trim();
  const senderAddress = String(process.env.ACS_EMAIL_SENDER || process.env.EMAIL_FROM || '').trim();
  const missing = [];
  if (!connectionString || !connectionString.toLowerCase().includes('endpoint=')) {
    missing.push('ACS_EMAIL_CONNECTION_STRING');
  }
  if (!senderAddress || senderAddress.includes('<from_domain>')) {
    missing.push('ACS_EMAIL_SENDER');
  }
  if (missing.length) {
    return { ok: false, missing };
  }
  return { ok: true, connectionString, senderAddress, to };
}

function readTextFile(filePath, maxChars) {
  try {
    let text = fs.readFileSync(filePath, 'utf8');
    if (maxChars && text.length > maxChars) {
      text = `${text.slice(0, maxChars)}\n... (truncated)`;
    }
    return text;
  } catch (error) {
    return '';
  }
}

function buildEmailHtml(args, meta = {}) {
  const isStart = args.type === 'workflow-start';
  const passed = !isStart && args.status === 'success';
  const statusLabel = isStart ? 'STARTED' : passed ? 'SUCCESS' : 'FAILED';
  const statusBg = isStart ? '#e7f0fa' : passed ? '#e8f6ee' : '#fdecea';
  const statusColor = isStart ? '#1f4e79' : passed ? '#1b7a3d' : '#b42318';
  const runAt = formatRunDateTime(meta.runAt);
  const font = 'font-family:Calibri,Arial,Helvetica,sans-serif;';
  const metaCell = `${font}padding:8px 0 8px 0;font-size:13px;color:#4a5b6b;`;

  const conflictSection = args.hasConflict
    ? [
        `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0 0 16px 0;border:1px solid #f3c2c2;background:#fdecea;border-radius:4px;">`,
        `<tr><td style="${font}padding:12px 14px;font-size:13px;color:#7a271a;">`,
        `<strong>Conflicts detected (${args.conflictCount || 0})</strong> - the affected branches were left unchanged. Resolve manually, then re-run.`,
        args.conflictPreview
          ? `<pre style="${font}white-space:pre-wrap;font-size:12px;margin:10px 0 0 0;color:#7a271a;">${escapeHtml(args.conflictPreview)}</pre>`
          : '',
        `</td></tr></table>`,
      ].join('')
    : '';

  const snippetSection = args.reportSnippet
    ? [
        `<p style="${font}font-size:14px;color:#1d2b3a;margin:0 0 8px 0;"><strong>Summary report</strong></p>`,
        `<pre style="${font}white-space:pre-wrap;font-size:12px;background:#f4f8fc;border:1px solid #d3deea;border-radius:4px;padding:12px 14px;color:#1d2b3a;margin:0 0 16px 0;">${escapeHtml(args.reportSnippet)}</pre>`,
      ].join('')
    : '';

  const intro = isStart
    ? 'The cascade merge workflow has started.'
    : `The cascade merge workflow completed with status <strong>${escapeHtml(args.status || '')}</strong>.`;

  const attachmentNote = meta.attachedCount
    ? `<p style="${font}font-size:15px;color:#1d2b3a;margin:18px 0 0 0;">See the attached report/conflict log file(s) for full detail.</p>`
    : '';

  return [
    `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#eef2f6;padding:24px 0;">`,
    `<tr><td align="center">`,
    `<table role="presentation" width="640" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #d3deea;border-radius:6px;">`,
    `<tr><td style="background:#1f4e79;padding:22px 24px;">`,
    `<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>`,
    `<td style="${font}color:#ffffff;font-size:20px;font-weight:bold;">Cascade Merge ${isStart ? 'Started' : 'Summary'}</td>`,
    `<td align="right" style="${font}width:110px;">`,
    `<span style="display:inline-block;background:${statusBg};color:${statusColor};padding:5px 12px;border-radius:12px;font-size:12px;font-weight:bold;">${statusLabel}</span>`,
    `</td></tr></table>`,
    `</td></tr>`,
    `<tr><td style="padding:20px 24px 8px 24px;">`,
    `<p style="${font}font-size:15px;color:#1d2b3a;margin:0 0 14px 0;">Hi,</p>`,
    `<p style="${font}font-size:15px;color:#1d2b3a;margin:0 0 16px 0;">${intro}</p>`,
    `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0 0 16px 0;border-top:1px solid #e4ebf2;border-bottom:1px solid #e4ebf2;">`,
    `<tr>`,
    `<td style="${metaCell}" width="34%"><strong style="color:#1f4e79;">Run at</strong><br/>${escapeHtml(runAt)}</td>`,
    `<td style="${metaCell}" width="33%"><strong style="color:#1f4e79;">Conflicts</strong><br/>${args.hasConflict ? `${args.conflictCount || 0} detected` : 'None'}</td>`,
    `<td style="${metaCell}" width="33%"><strong style="color:#1f4e79;">Run</strong><br/><a href="${escapeHtml(args.runUrl || '')}" style="color:#1f4e79;">${escapeHtml(args.runId || 'view run')}</a></td>`,
    `</tr></table>`,
    conflictSection,
    snippetSection,
    attachmentNote,
    `</td></tr>`,
    `<tr><td style="${font}padding:14px 24px 18px 24px;font-size:12px;color:#7a8794;border-top:1px solid #e4ebf2;">This is an automated mail from the Cascade Merge workflow.</td></tr>`,
    `</table>`,
    `</td></tr></table>`,
  ].join('');
}

function buildPlainText(args) {
  const lines = [
    `Cascade merge ${args.type === 'workflow-start' ? 'workflow started' : `workflow completed with status '${args.status || ''}'`}.`,
    `Run: ${args.runUrl || ''}`,
  ];
  if (args.hasConflict) {
    lines.push('', `Conflicts detected (${args.conflictCount || 0}):`);
    if (args.conflictPreview) {
      lines.push(args.conflictPreview);
    }
  }
  if (args.reportSnippet) {
    lines.push('', 'Summary report snippet:', args.reportSnippet);
  }
  return lines.join('\n');
}

function buildAttachments(paths) {
  const attachments = [];
  const skipped = [];
  let total = 0;
  for (const filePath of paths) {
    let stat;
    try {
      stat = fs.statSync(filePath);
    } catch (error) {
      skipped.push(`${filePath} (not found)`);
      continue;
    }
    if (total + stat.size > ACS_SAFE_ATTACHMENT_BYTES) {
      skipped.push(`${filePath} (${(stat.size / (1024 * 1024)).toFixed(1)} MB, budget exceeded)`);
      continue;
    }
    total += stat.size;
    attachments.push({
      name: path.basename(filePath),
      contentType: CONTENT_TYPES[path.extname(filePath).toLowerCase()] || 'application/octet-stream',
      contentInBase64: fs.readFileSync(filePath).toString('base64'),
      size: stat.size,
    });
  }
  return { attachments, skipped, total };
}

function isAcsPayloadTooLarge(error) {
  const text = String(error && error.message ? error.message : error);
  return /less than 10 mb|payload.*(too large|exceed)|maximum.*size/i.test(text);
}

async function sendAcsMessage(client, message) {
  const poller = await client.beginSend(message);
  const result = await poller.pollUntilDone();
  if (result && result.status && result.status !== 'Succeeded') {
    const detail = result.error && result.error.message ? result.error.message : 'send failed';
    throw new Error(`ACS email status ${result.status}: ${detail}`);
  }
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  args.to = [...new Set(args.to)];
  args.conflictPreview = args.conflictPreviewFile ? readTextFile(args.conflictPreviewFile, 2000) : '';
  args.reportSnippet = args.reportSnippetFile ? readTextFile(args.reportSnippetFile, 2500) : '';

  if (!args.type) {
    throw new Error('--type is required (workflow-start or workflow-end)');
  }
  if (!args.subject) {
    throw new Error('--subject is required');
  }
  if (args.to.length === 0) {
    console.log('cascade-merge:acs-email=skipped no-recipient');
    process.exit(2);
  }

  const { attachments, skipped, total } = buildAttachments(args.attach);
  for (const note of skipped) {
    console.warn(`Attachment skipped: ${note}`);
  }

  const html = buildEmailHtml(args, { runAt: new Date(), attachedCount: attachments.length });
  if (args.dumpHtml) {
    fs.writeFileSync(args.dumpHtml, html, 'utf8');
  }

  if (args.dryRun) {
    console.log(`DRY RUN: subject="${args.subject}"`);
    console.log(`DRY RUN: to=${args.to.join(', ')}`);
    console.log(`DRY RUN: attachments=${attachments.length} (${(total / 1024).toFixed(0)} KB)${args.dumpHtml ? ` html=${args.dumpHtml}` : ''}`);
    process.exit(0);
  }

  const acs = resolveAcsConfig(args.to);
  if (!acs.ok) {
    console.log(`cascade-merge:acs-email=skipped missing-config: ${acs.missing.join(', ')}`);
    process.exit(2);
  }

  const { EmailClient } = require('@azure/communication-email');
  const client = new EmailClient(acs.connectionString);
  const message = {
    senderAddress: acs.senderAddress,
    content: {
      subject: args.subject,
      html,
      plainText: buildPlainText(args),
    },
    recipients: {
      to: acs.to.map((address) => ({ address })),
    },
  };
  if (attachments.length) {
    message.attachments = attachments.map(({ name, contentType, contentInBase64 }) => ({ name, contentType, contentInBase64 }));
  }

  try {
    await sendAcsMessage(client, message);
  } catch (error) {
    if (!message.attachments || !isAcsPayloadTooLarge(error)) {
      throw error;
    }
    console.warn(`Attachments dropped after ACS 10 MB reject: ${error.message}`);
    delete message.attachments;
    message.content.html = buildEmailHtml(args, { runAt: new Date(), attachedCount: 0 });
    await sendAcsMessage(client, message);
  }

  console.log(`cascade-merge:acs-email=sent -> ${acs.to.join(', ')}${attachments.length ? ` (${attachments.length} attachment(s))` : ''}`);
}

main().catch((error) => {
  console.error(`cascade-merge:acs-email=failed ${error.message}`);
  process.exit(1);
});
