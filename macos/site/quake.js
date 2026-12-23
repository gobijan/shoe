/* Shared interactive Quake Terminal overlay for Shoe landing page & docs */
(function () {
  var VERSION = '1.2.4';
  var siteRoot = document.body.getAttribute('data-site-root') || '';

  function detectLocation() {
    if (!siteRoot) {
      return { path: '~', area: 'home', slug: '' };
    }
    if (siteRoot === '../') {
      return { path: '~/docs', area: 'docs', slug: '' };
    }
    var segs = window.location.pathname.replace(/\/+$/, '').split('/');
    var slug = segs[segs.length - 1] || '';
    if (slug === 'index.html' && segs.length > 1) slug = segs[segs.length - 2] || '';
    return {
      path: slug && slug !== 'docs' ? '~/docs/' + slug : '~/docs',
      area: 'docs',
      slug: slug && slug !== 'docs' ? slug : ''
    };
  }

  var loc = detectLocation();

  var places = {
    home: { url: siteRoot || './', label: 'home', desc: 'Landing page' },
    docs: { url: siteRoot + 'docs/', label: 'docs', desc: 'Documentation overview' },
    changelog: { url: siteRoot + 'docs/changelog/', label: 'changelog', desc: 'Release history & notes' },
    github: { url: 'https://github.com/gobijan/shoe', label: 'github', desc: 'Source repository', external: true },
    releases: { url: 'https://github.com/gobijan/shoe/releases/latest', label: 'releases', desc: 'Latest macOS download', external: true },
    issues: { url: 'https://github.com/gobijan/shoe/issues', label: 'issues', desc: 'Bug reports & ideas', external: true },
    llms: { url: siteRoot + 'llms.txt', label: 'llms.txt', desc: 'LLM-friendly site index' },
    'llms-full': { url: siteRoot + 'llms-full.txt', label: 'llms-full.txt', desc: 'All docs in one text file' }
  };

  var placeAliases = {
    '/': 'home',
    '~': 'home',
    repo: 'github',
    download: 'releases',
    overview: 'docs',
    changes: 'changelog',
    'whats-new': 'changelog',
    'llms.txt': 'llms',
    'llms-full.txt': 'llms-full'
  };

  var quake = document.getElementById('quake');
  if (!quake) {
    quake = document.createElement('dialog');
    quake.id = 'quake';
    quake.setAttribute('aria-label', 'Quake terminal');
    quake.innerHTML =
      '<div class="quake-bar">' +
      '  <span class="quake-path" id="quake-path"></span>' +
      '  <nav class="quake-nav" aria-label="Quake navigation">' +
      '    <a href="' + places.home.url + '"' + (loc.area === 'home' ? ' class="is-active"' : '') + '>home</a>' +
      '    <a href="' + places.docs.url + '"' + (loc.area === 'docs' && loc.slug !== 'changelog' ? ' class="is-active"' : '') + '>docs</a>' +
      '    <a href="' + places.changelog.url + '"' + (loc.slug === 'changelog' ? ' class="is-active"' : '') + '>changelog</a>' +
      '    <a href="' + places.github.url + '" target="_blank" rel="noopener">github</a>' +
      '    <a href="' + places.releases.url + '" class="quake-hide-sm" target="_blank" rel="noopener">releases</a>' +
      '    <a href="' + places.llms.url + '" class="quake-hide-sm">llms.txt</a>' +
      '    <button type="button" id="quake-close" aria-label="Close Quake terminal">esc</button>' +
      '  </nav>' +
      '</div>' +
      '<div class="quake-term">' +
      '  <div id="quake-out" role="log" aria-relevant="additions"></div>' +
      '  <form class="quake-line" id="quake-form">' +
      '    <span class="quake-prompt" id="quake-prompt" aria-hidden="true"></span>' +
      '    <input id="quake-in" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false" aria-label="Quake terminal command">' +
      '  </form>' +
      '</div>';
    document.body.appendChild(quake);
  }
  if (!quake.showModal) return;

  var pathEl = document.getElementById('quake-path');
  var promptEl = document.getElementById('quake-prompt');
  if (pathEl) pathEl.textContent = loc.path;
  if (promptEl) promptEl.textContent = loc.path + ' ❯';

  var out = document.getElementById('quake-out');
  var input = document.getElementById('quake-in');
  var form = document.getElementById('quake-form');
  var closeBtn = document.getElementById('quake-close');
  var docsCache = null;
  var history = [];
  var histIdx = 0;
  var lastFocused = null;

  function loadDocs() {
    if (docsCache) return Promise.resolve(docsCache);
    return fetch(siteRoot + 'docs/search.json')
      .then(function (r) { return r.json(); })
      .then(function (data) { docsCache = data; return data; })
      .catch(function () { return []; });
  }

  function docUrl(slug) {
    return siteRoot + 'docs/' + (slug ? slug + '/' : '');
  }

  function docDisplayPath(slug) {
    return '/docs/' + (slug ? slug + '/' : '');
  }

  function docSlug(doc) {
    return doc.slug || 'overview';
  }

  function normalizePathArg(raw) {
    var s = (raw || '').toLowerCase().trim();
    if (s === '/' || s === '~' || s === '~/' || s === '.' || s === './' || s === '..' || s === '../') {
      return s;
    }
    return s.replace(/^~\//, '').replace(/^\/+/, '').replace(/\/+$/, '');
  }

  function findDoc(docs, query) {
    var q = normalizePathArg(query).replace(/^docs\//, '');
    if (!q) return null;
    if (q === 'index' || q === 'overview' || q === 'shoe' || q === 'what-is-shoe') {
      return docs.find(function (d) { return !d.slug; }) || docs[0];
    }
    return (
      docs.find(function (d) { return d.slug === q; }) ||
      docs.find(function (d) { return d.slug.indexOf(q) === 0; }) ||
      docs.find(function (d) { return d.title.toLowerCase().indexOf(q) !== -1; })
    );
  }

  function print(text, color) {
    var d = document.createElement('div');
    d.textContent = text;
    if (color) d.style.color = 'var(--t-' + color + ')';
    out.appendChild(d);
    return d;
  }

  function printLink(prefix, label, href, suffix, external) {
    var d = document.createElement('div');
    if (prefix) d.appendChild(document.createTextNode(prefix));
    var a = document.createElement('a');
    a.className = 'quake-link';
    a.href = href;
    a.textContent = label;
    if (external) {
      a.target = '_blank';
      a.rel = 'noopener';
    }
    d.appendChild(a);
    if (suffix) {
      var s = document.createElement('span');
      s.style.color = 'var(--t-b0)';
      s.textContent = suffix;
      d.appendChild(s);
    }
    out.appendChild(d);
    return d;
  }

  function scrollBottom() {
    input.scrollIntoView({ block: 'nearest' });
  }

  function isCurrentPlace(key) {
    if (key === 'home') return loc.area === 'home';
    if (key === 'docs') return loc.area === 'docs' && !loc.slug;
    if (key === 'changelog') return loc.area === 'docs' && loc.slug === 'changelog';
    return false;
  }

  function isCurrentDoc(doc) {
    return loc.area === 'docs' && loc.slug === (doc.slug || '');
  }

  function navigatePlace(key) {
    var p = places[key];
    if (!p) return;
    if (isCurrentPlace(key)) {
      print('Already at ' + loc.path, 'b0');
      return;
    }
    if (p.external) {
      printLink('Opening ', p.label, p.url, ' (' + p.url.replace(/^https?:\/\//, '') + ')', true);
      window.open(p.url, '_blank', 'noopener');
      return;
    }
    window.location.href = p.url;
  }

  function navigateDoc(doc) {
    if (isCurrentDoc(doc)) {
      print('Already at ' + loc.path, 'b0');
      return;
    }
    window.location.href = docUrl(doc.slug);
  }

  function runDocsList() {
    return loadDocs().then(function (docs) {
      if (!docs.length) {
        print('Docs index unavailable.', 'r1');
        return;
      }
      docs.forEach(function (d) {
        var name = docSlug(d);
        var pad = ' '.repeat(Math.max(2, 20 - name.length));
        printLink('', name, docUrl(d.slug), pad + d.title);
      });
      print('Tip: run "open <topic>", "man <topic>", or "grep <query>".', 'b0');
    });
  }

  function runLs() {
    print('Site:', 'r3');
    ['home', 'docs', 'github', 'releases', 'issues', 'llms', 'llms-full'].forEach(function (k) {
      var p = places[k];
      var pad = ' '.repeat(Math.max(2, 20 - p.label.length));
      printLink('  ', p.label, p.url, pad + p.desc, !!p.external);
    });
    print('');
    print('Docs:', 'r3');
    return loadDocs().then(function (docs) {
      if (!docs.length) {
        print('  Docs index unavailable.', 'r1');
        return;
      }
      docs.forEach(function (d) {
        var name = docSlug(d);
        var pad = ' '.repeat(Math.max(2, 20 - name.length));
        printLink('  ', name, docUrl(d.slug), pad + d.title);
      });
    });
  }

  function runMan(args) {
    var topic = args.join(' ').trim();
    if (!topic) return runDocsList();
    return loadDocs().then(function (docs) {
      var doc = findDoc(docs, topic);
      if (!doc) {
        print('No manual entry for "' + topic + '". Run "ls" to list topics.', 'r1');
        return;
      }
      print(doc.title + ' (' + doc.section + ')', 'r3');
      print(doc.description);
      if (doc.headings && doc.headings.length) {
        print('');
        print('Sections:', 'b0');
        doc.headings.forEach(function (h) {
          print('  • ' + h);
        });
      }
      print('');
      printLink('Read full page → ', docDisplayPath(doc.slug), docUrl(doc.slug), '');
    });
  }

  function runGrep(args) {
    var q = args.join(' ').trim().toLowerCase();
    if (!q) {
      print('Usage: grep <query>  (e.g. grep quake, grep 7577, grep ssh)', 'b0');
      return Promise.resolve();
    }
    var terms = q.split(/\s+/);
    return loadDocs().then(function (docs) {
      var matches = [];
      docs.forEach(function (doc) {
        var titleL = doc.title.toLowerCase();
        var headsL = (doc.headings || []).join(' ').toLowerCase();
        var bodyL = (doc.text || '').toLowerCase();
        var score = 0;
        for (var i = 0; i < terms.length; i++) {
          var t = terms[i];
          var hit = false;
          if (titleL.indexOf(t) !== -1) { score += 10; hit = true; }
          if (headsL.indexOf(t) !== -1) { score += 6; hit = true; }
          if (bodyL.indexOf(t) !== -1) { score += 2; hit = true; }
          if (!hit) return;
        }
        var snippet = doc.description;
        var pos = bodyL.indexOf(terms[0]);
        if (pos !== -1) {
          var start = Math.max(0, pos - 36);
          var end = Math.min(doc.text.length, pos + 84);
          snippet = (start > 0 ? '…' : '') + doc.text.slice(start, end).trim() + (end < doc.text.length ? '…' : '');
        }
        matches.push({ doc: doc, score: score, snippet: snippet });
      });
      matches.sort(function (a, b) { return b.score - a.score; });
      if (!matches.length) {
        print('No matches for "' + q + '".', 'r1');
        return;
      }
      matches.slice(0, 6).forEach(function (m) {
        printLink('', docSlug(m.doc), docUrl(m.doc.slug), '  ' + m.doc.title);
        print('  ' + m.snippet, 'b0');
      });
    });
  }

  function runNavigate(args, defaultTarget) {
    var raw = normalizePathArg(args[0] || '');
    if (!raw) {
      navigatePlace(defaultTarget || 'docs');
      return Promise.resolve();
    }
    if (raw === '.' || raw === './') {
      print('Already at ' + loc.path, 'b0');
      return Promise.resolve();
    }
    if (raw === '..' || raw === '../') {
      if (loc.slug) {
        navigatePlace('docs');
      } else if (loc.area === 'docs') {
        navigatePlace('home');
      } else {
        print('Already at ~', 'b0');
      }
      return Promise.resolve();
    }
    if (raw === '~/') raw = '~';
    var target = placeAliases[raw] || raw;
    if (Object.prototype.hasOwnProperty.call(places, target)) {
      navigatePlace(target);
      return Promise.resolve();
    }
    return loadDocs().then(function (docs) {
      var doc = findDoc(docs, raw);
      if (!doc) {
        print('Unknown destination: ' + raw + ' (try "ls")', 'r1');
        return;
      }
      navigateDoc(doc);
    });
  }

  var cmds = {
    help: function () {
      print('Navigation:', 'r3');
      print('  ls               list site pages and docs topics');
      print('  open <target>    jump to home, docs, github, releases, or any doc page');
      print('  cd <target>      same as open ("cd .." goes up, "cd" goes home)');
      print('  home / docs / github / releases / issues / llms.txt');
      print('  pwd              show current path');
      print('');
      print('Docs & Shoe:', 'r3');
      print('  man <topic>      preview a docs topic (e.g. man sessions, man ssh)');
      print('  grep <query>     search all docs (e.g. grep 7577, grep quake)');
      print('  shoe             about Shoe ' + VERSION);
      print('  install          show Homebrew install command');
      print('  bench            compare Shoe against kitty and Ghostty');
      if (window.shoeApplyTheme) {
        print('  theme <name>     preview a terminal theme (e.g. theme nord)');
      }
      print('  quake            show shoe.ini options for the Quake terminal');
      print('  clear / exit     clear output or close (Esc)');
    },
    ls: runLs,
    pwd: function () { print(loc.path); },
    home: function () { navigatePlace('home'); },
    docs: function (args) {
      if (args.length) return runMan(args);
      if (isCurrentPlace('docs')) return runDocsList();
      navigatePlace('docs');
      return Promise.resolve();
    },
    github: function () { navigatePlace('github'); },
    repo: function () { navigatePlace('github'); },
    releases: function () { navigatePlace('releases'); },
    download: function () { navigatePlace('releases'); },
    issues: function () { navigatePlace('issues'); },
    llms: function () { navigatePlace('llms'); },
    'llms-full': function () { navigatePlace('llms-full'); },
    man: runMan,
    cat: runMan,
    grep: runGrep,
    search: runGrep,
    open: function (args) { return runNavigate(args, 'docs'); },
    go: function (args) { return runNavigate(args, 'docs'); },
    cd: function (args) { return runNavigate(args, 'home'); },
    shoe: function () {
      print('Shoe ' + VERSION + ': The persistent terminal for Mac', 'r3');
      print('Stack:   AppKit · Core Animation · CoreText · pixman · shoed');
      print('Speed:   75 ms startup · 31 MiB idle · 0.04% idle CPU');
      print('License: MIT (github.com/gobijan/shoe)', 'b0');
    },
    install: function () {
      print('brew install --cask gobijan/tap/shoe', 'r2');
      printLink('or download Shoe.app from ', 'github.com/gobijan/shoe/releases', places.releases.url, '', true);
    },
    theme: function (args) {
      var name = args[0];
      var themes = window.FOOT_THEMES || {};
      var names = Object.keys(themes).sort();
      if (!window.shoeApplyTheme || !names.length) {
        print('Theme preview is available on Home ("home").', 'b0');
        return;
      }
      if (!name) {
        print(names.slice(0, 18).join('  ') + '  … (' + names.length + ' total)');
      } else if (name === 'default' || themes[name]) {
        window.shoeApplyTheme(name === 'default' ? '' : name);
        print('Applied theme: ' + name, 'r2');
      } else {
        print('Unknown theme: ' + name, 'r1');
      }
    },
    bench: function () {
      print('                     Shoe    kitty  Ghostty');
      print('startup (ms)           75      683      155');
      print('idle memory (MiB)      31       86       62');
      print('idle CPU (%)         0.04     0.29     0.65');
      print('idle wakeups (/s)     0.3      2.3     16.2');
      print('scrolling (MiB/s)      48        9       46');
    },
    quake: function () {
      print('[main]', 'r4');
      print('macos-quake-hotkey=Option+grave');
      print('macos-quake-position=top');
      print('macos-quake-size=50');
      print('macos-quake-auto-hide=yes');
    },
    clear: function () { out.replaceChildren(); },
    exit: function () { hide(); }
  };

  var noArgCmds = {
    home: true, github: true, repo: true, releases: true, download: true,
    issues: true, llms: true, 'llms-full': true, 'llms.txt': true, 'llms-full.txt': true,
    overview: true, ls: true, pwd: true, clear: true, exit: true,
    shoe: true, install: true, bench: true, quake: true
  };

  function longestCommonPrefix(list) {
    if (!list.length) return '';
    var prefix = list[0];
    for (var i = 1; i < list.length; i++) {
      while (list[i].indexOf(prefix) !== 0) {
        prefix = prefix.slice(0, -1);
        if (!prefix) return '';
      }
    }
    return prefix;
  }

  function uniqueSorted(list) {
    var seen = Object.create(null);
    var res = [];
    for (var i = 0; i < list.length; i++) {
      var v = list[i];
      if (v && !seen[v]) {
        seen[v] = true;
        res.push(v);
      }
    }
    res.sort();
    return res;
  }

  function applyCompletion(prefix, candidates, rebuild, addSpaceFn) {
    var matches = uniqueSorted(candidates).filter(function (c) {
      return c.indexOf(prefix) === 0;
    });
    if (!matches.length) return;
    if (matches.length === 1) {
      var trail = addSpaceFn && addSpaceFn(matches[0]) ? ' ' : '';
      input.value = rebuild(matches[0]) + trail;
      return;
    }
    var lcp = longestCommonPrefix(matches);
    if (lcp.length > prefix.length) {
      input.value = rebuild(lcp);
    } else {
      print(matches.slice(0, 16).join('  ') + (matches.length > 16 ? '  …' : ''), 'b0');
      scrollBottom();
    }
  }

  function hide() {
    if (!quake.open || quake.classList.contains('hiding')) return;
    quake.classList.add('hiding');
    var done = false;
    function finish() {
      if (done) return;
      done = true;
      quake.classList.remove('hiding');
      if (quake.open) quake.close();
    }
    quake.addEventListener('animationend', finish, { once: true });
    setTimeout(finish, 240);
  }

  quake.addEventListener('close', function () {
    if (lastFocused && typeof lastFocused.focus === 'function') {
      lastFocused.focus();
    }
    lastFocused = null;
  });

  function toggleQuake() {
    if (quake.open) return hide();
    lastFocused = document.activeElement;
    if (!out.childNodes.length) {
      print('Shoe ' + VERSION + ' · Quake Terminal. Press Option+` anywhere on macOS.');
      print('Navigate with home, docs, github, open <page>, or grep <query>. Tab completes.', 'b0');
    }
    quake.showModal();
    input.focus();
  }

  form.addEventListener('submit', function (e) {
    e.preventDefault();
    var raw = input.value.trim();
    var parts = raw ? raw.split(/\s+/) : [];
    var name = (parts[0] || '').toLowerCase();
    var args = parts.slice(1);

    var line = document.createElement('div');
    var promptSpan = document.createElement('b');
    promptSpan.style.color = 'var(--t-r5)';
    promptSpan.textContent = loc.path + ' ❯ ';
    line.appendChild(promptSpan);
    line.appendChild(document.createTextNode(raw));
    out.appendChild(line);

    if (raw) {
      history.push(raw);
      histIdx = history.length;
    }

    input.value = '';
    if (name) {
      if (Object.prototype.hasOwnProperty.call(cmds, name)) {
        var res = cmds[name](args);
        if (res && typeof res.then === 'function') {
          res.then(scrollBottom);
          return;
        }
      } else if (!args.length && Object.prototype.hasOwnProperty.call(placeAliases, name)) {
        navigatePlace(placeAliases[name]);
      } else if (!args.length) {
        loadDocs().then(function (docs) {
          var exact = docs.find(function (d) { return docSlug(d) === name; });
          if (exact) {
            navigateDoc(exact);
          } else {
            print(name + ': command not found (try help or ls)', 'r1');
          }
          scrollBottom();
        });
        return;
      } else {
        print(name + ': command not found (try help or ls)', 'r1');
      }
    }
    scrollBottom();
  });

  input.addEventListener('keydown', function (e) {
    if (e.key === 'ArrowUp') {
      if (histIdx > 0) {
        e.preventDefault();
        histIdx--;
        input.value = history[histIdx];
      }
    } else if (e.key === 'ArrowDown') {
      if (histIdx < history.length) {
        e.preventDefault();
        histIdx++;
        input.value = histIdx < history.length ? history[histIdx] : '';
      }
    } else if (e.key === 'Tab') {
      e.preventDefault();
      var val = input.value;
      var tokens = val.split(/\s+/);
      var cmd0 = (tokens[0] || '').toLowerCase();
      if (tokens.length === 1) {
        loadDocs().then(function (docs) {
          var list = Object.keys(cmds).concat(['llms.txt', 'llms-full.txt']);
          docs.forEach(function (d) { list.push(docSlug(d)); });
          applyCompletion(
            cmd0,
            list,
            function (m) { return m; },
            function (m) { return Object.prototype.hasOwnProperty.call(cmds, m) && !noArgCmds[m]; }
          );
        });
      } else if (tokens.length === 2 && /^(open|cd|go)$/.test(cmd0)) {
        var q2 = tokens[1].toLowerCase();
        loadDocs().then(function (docs) {
          var list = Object.keys(places);
          docs.forEach(function (d) { list.push(docSlug(d)); });
          applyCompletion(q2, list, function (m) { return tokens[0] + ' ' + m; });
        });
      } else if (tokens.length === 2 && /^(man|cat|docs)$/.test(cmd0)) {
        var q3 = tokens[1].toLowerCase();
        loadDocs().then(function (docs) {
          var list = docs.map(docSlug);
          applyCompletion(q3, list, function (m) { return tokens[0] + ' ' + m; });
        });
      } else if (tokens.length === 2 && cmd0 === 'theme' && window.shoeApplyTheme) {
        var q4 = tokens[1].toLowerCase();
        var tnames = ['default'].concat(Object.keys(window.FOOT_THEMES || {}));
        applyCompletion(q4, tnames, function (m) { return tokens[0] + ' ' + m; });
      }
    }
  });

  if (closeBtn) closeBtn.addEventListener('click', hide);
  quake.addEventListener('cancel', function (e) { e.preventDefault(); hide(); });
  quake.addEventListener('click', function (e) {
    if (e.target === quake) hide();
    else if (e.target.closest('a, button')) return;
    else if (!window.getSelection().toString()) input.focus();
  });

  var navQuake = document.getElementById('nav-quake');
  if (navQuake) navQuake.addEventListener('click', toggleQuake);

  var quakeShowBtn = document.getElementById('quake-show');
  if (quakeShowBtn) quakeShowBtn.addEventListener('click', toggleQuake);

  document.addEventListener('keydown', function (e) {
    if (e.metaKey || e.ctrlKey) return;
    if (quake.open) {
      if (e.altKey && e.code === 'Backquote') {
        e.preventDefault();
        hide();
      }
      return;
    }
    if (e.code !== 'Backquote' && e.code !== 'IntlBackslash') return;
    if (e.shiftKey && !e.altKey) return;
    if (e.target.closest && e.target.closest('input, textarea, select, [contenteditable]')) return;
    e.preventDefault();
    toggleQuake();
  });

  window.shoeToggleQuake = toggleQuake;
})();
