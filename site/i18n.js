// EN/RU switch. Every text of the page is in index.html in both languages
// (lang="en" / lang="ru" elements); style.css shows the one matching <html lang>.
// Choice: ?lang=en|ru, else the one remembered, else the browser's language.
(function () {
  "use strict";
  var titles = {
    en: "Live Dictate — local dictation, transcription and speech for the Mac",
    ru: "Live Dictate — локальная диктовка, расшифровка и озвучка для Mac"
  };
  var descriptions = {
    en: "A macOS menu-bar app: streaming dictation, file transcription with speakers and Russian speech, all running on your Mac with GigaAM and audio.cpp.",
    ru: "Приложение для строки меню macOS: потоковая диктовка, расшифровка файлов с говорящими и русская озвучка — всё работает на вашем Mac, на GigaAM и audio.cpp."
  };

  function stored() {
    try { return localStorage.getItem("lang"); } catch (e) { return null; }
  }

  function remember(lang) {
    try { localStorage.setItem("lang", lang); } catch (e) { /* private mode: not remembered */ }
  }

  function initial() {
    var early = document.documentElement.lang;  // set by the inline script in <head>
    if (early === "en" || early === "ru") { return early; }
    var asked = new URLSearchParams(location.search).get("lang");
    if (asked === "en" || asked === "ru") { return asked; }
    var saved = stored();
    if (saved === "en" || saved === "ru") { return saved; }
    var nav = (navigator.languages && navigator.languages[0]) || navigator.language || "en";
    return /^ru\b/i.test(nav) ? "ru" : "en";
  }

  function apply(lang) {
    document.documentElement.lang = lang;
    document.title = titles[lang];
    var meta = document.querySelector('meta[name="description"]');
    if (meta) { meta.setAttribute("content", descriptions[lang]); }
    var buttons = document.querySelectorAll(".langs button");
    for (var i = 0; i < buttons.length; i++) {
      buttons[i].setAttribute("aria-pressed", String(buttons[i].getAttribute("data-lang") === lang));
    }
    // Attributes cannot hold both languages: aria-labels come from data-label-en / -ru.
    var labelled = document.querySelectorAll("[data-label-" + lang + "]");
    for (var j = 0; j < labelled.length; j++) {
      labelled[j].setAttribute("aria-label", labelled[j].getAttribute("data-label-" + lang));
    }
  }

  document.addEventListener("DOMContentLoaded", function () {
    apply(initial());
    var buttons = document.querySelectorAll(".langs button");
    for (var i = 0; i < buttons.length; i++) {
      buttons[i].addEventListener("click", function (event) {
        var lang = event.currentTarget.getAttribute("data-lang");
        remember(lang);
        apply(lang);
        // Keep ?lang= in step, so a copied link shows the same language.
        var url = new URL(location.href);
        if (url.searchParams.has("lang")) {
          url.searchParams.set("lang", lang);
          history.replaceState(null, "", url);
        }
      });
    }
  });
})();
