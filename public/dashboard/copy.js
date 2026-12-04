// Click (or Enter/Space) on a job or issue ID copies it. The only script on the page;
// everything else works without it.
(function () {
  function copy(el) {
    var text = el.getAttribute('data-copy');
    if (!text || !navigator.clipboard) return;
    navigator.clipboard.writeText(text).then(function () {
      el.classList.add('copied');
      setTimeout(function () { el.classList.remove('copied'); }, 1200);
    });
  }
  document.addEventListener('click', function (e) {
    var el = e.target.closest('[data-copy]');
    if (el) { e.preventDefault(); copy(el); }
  });
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Enter' && e.key !== ' ') return;
    var el = e.target.closest && e.target.closest('[data-copy]');
    if (el) { e.preventDefault(); copy(el); }
  });
})();
