# Builds the docs pages of the website.
# Each page's content lives in website\pages\<slug>.html; this wraps it in the
# shared layout (header, sidebar, prev/next links, footer) and writes docs\<slug>.html,
# which GitHub Pages serves. docs\index.html (the home page) is edited by hand.
#   powershell -File website\build.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$out  = Join-Path $root 'docs'

# Sidebar order: group, slug, title
$pages = @(
    @('Start',     'install',              'Install'),
    @('Start',     'getting-started',      'Getting started'),
    @('Storage',   'google-drive',         'Google Drive'),
    @('Storage',   'cloudflare-r2',        'Cloudflare R2'),
    @('Storage',   'google-cloud-storage', 'Google Cloud Storage'),
    @('Using it',  'multiple-drives',      'Multiple drives'),
    @('Using it',  'performance',          'Performance & tuning'),
    @('Using it',  'how-it-works',         'How it works'),
    @('Help',      'troubleshooting',      'Troubleshooting'),
    @('Help',      'faq',                  'FAQ'),
    @('Help',      'contributing',         'Contributing')
)

$logo = '<svg viewBox="0 0 32 32" aria-hidden="true"><g fill="#1a73e8"><circle cx="9" cy="20" r="7"/><circle cx="16.5" cy="13.5" r="8.5"/><circle cx="23" cy="18" r="7"/><rect x="9" y="18" width="14" height="9"/></g><rect x="10" y="21" width="12" height="3" rx="1.5" fill="#fff"/></svg>'

for ($i = 0; $i -lt $pages.Count; $i++) {
    $slug = $pages[$i][1]; $title = $pages[$i][2]
    $body = Get-Content (Join-Path $PSScriptRoot "pages\$slug.html") -Raw -Encoding UTF8

    $side = New-Object System.Text.StringBuilder
    $group = ''
    foreach ($p in $pages) {
        if ($p[0] -ne $group) {
            if ($group) { [void]$side.Append("</ul>`n") }
            $group = $p[0]
            [void]$side.Append("      <h4>$group</h4>`n      <ul>`n")
        }
        $cls = if ($p[1] -eq $slug) { ' class="active"' } else { '' }
        [void]$side.Append("        <li><a$cls href=""$($p[1]).html"">$($p[2])</a></li>`n")
    }
    [void]$side.Append('      </ul>')

    $prev = if ($i -gt 0) { $pages[$i - 1] } else { $null }
    $next = if ($i -lt $pages.Count - 1) { $pages[$i + 1] } else { $null }
    $pager = '<nav class="pager">'
    $pager += if ($prev) { "<a href=""$($prev[1]).html""><small>Previous</small>$($prev[2])</a>" } else { '<span></span>' }
    $pager += if ($next) { "<a class=""next"" href=""$($next[1]).html""><small>Next</small>$($next[2])</a>" } else { '<span></span>' }
    $pager += '</nav>'

    $html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$title &middot; Cloud Drive</title>
<link rel="icon" href="favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="style.css">
</head>
<body>

<header class="site-header">
  <div class="wrap">
    <a class="brand" href="./">$logo Cloud Drive</a>
    <nav class="nav">
      <a href="install.html">Install</a>
      <a class="active" href="getting-started.html">Docs</a>
      <a class="hide-sm" href="faq.html">FAQ</a>
      <a href="https://github.com/trazhub/cloud-drive">GitHub</a>
    </nav>
  </div>
</header>

<div class="wrap docs">
  <aside class="sidebar">
$side
  </aside>
  <main class="content">
$($body.Trim())
$pager
  </main>
</div>

<footer>
  <div class="wrap">
    <span>Cloud Drive &middot; MIT License &middot; built on <a href="https://rclone.org">rclone</a> and <a href="https://winfsp.dev">WinFsp</a></span>
    <span><a href="https://github.com/trazhub/cloud-drive/edit/main/website/pages/$slug.html">Edit this page</a> &middot; <a href="https://github.com/trazhub/cloud-drive/issues">Report an issue</a></span>
  </div>
</footer>
<script src="site.js"></script>
</body>
</html>
"@
    [IO.File]::WriteAllText((Join-Path $out "$slug.html"), $html, (New-Object System.Text.UTF8Encoding $false))
    Write-Host "built docs\$slug.html"
}
