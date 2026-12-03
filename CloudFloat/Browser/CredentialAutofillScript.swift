import Foundation

/// Injected into the main frame of normal (non-private) tabs. It only detects login forms and
/// asks the native session for permission; it never holds or receives a saved password until
/// the user approves a fill prompt.
enum CredentialAutofillScript {
    static let source = """
    (function() {
      if (window.__cfCredentialAutofillInstalled) { return; }
      window.__cfCredentialAutofillInstalled = true;

      var lookupSent = false;
      var lastSubmitKey = null;

      function isVisible(element) {
        if (!element || element.disabled) { return false; }
        var rect = element.getBoundingClientRect ? element.getBoundingClientRect() : null;
        if (!rect || rect.width <= 0 || rect.height <= 0) { return false; }
        var style = window.getComputedStyle ? window.getComputedStyle(element) : null;
        if (style && (style.visibility === 'hidden' || style.display === 'none')) { return false; }
        return true;
      }

      function passwordFields() {
        var fields = document.querySelectorAll('input[type="password"]');
        return Array.prototype.filter.call(fields, isVisible);
      }

      function usernameFieldFor(passwordField) {
        var form = passwordField.form || (passwordField.closest ? passwordField.closest('form') : null);
        var root = form || document;
        var inputs = Array.prototype.slice.call(root.querySelectorAll('input')).filter(isVisible);
        var explicit = inputs.filter(function(input) {
          var type = (input.type || 'text').toLowerCase();
          if (type === 'password' || type === 'hidden' || type === 'checkbox' ||
              type === 'radio' || type === 'submit' || type === 'button') { return false; }
          var autocomplete = (input.getAttribute('autocomplete') || '').toLowerCase();
          var hint = ((input.name || '') + ' ' + (input.id || '') + ' ' +
                      (input.getAttribute('placeholder') || '')).toLowerCase();
          return autocomplete === 'username' ||
            /user|account|login|email|phone|mobile|账号|用户名|手机/.test(hint);
        });
        if (explicit.length) { return explicit[0]; }
        var textInputs = inputs.filter(function(input) {
          var type = (input.type || 'text').toLowerCase();
          return type === 'text' || type === 'email' || type === 'tel';
        });
        return textInputs.length ? textInputs[0] : null;
      }

      function notify(type, extra) {
        try {
          var payload = { type: type, url: location.href };
          if (extra) {
            for (var key in extra) {
              if (Object.prototype.hasOwnProperty.call(extra, key)) {
                payload[key] = extra[key];
              }
            }
          }
          window.webkit.messageHandlers.cfCredentials.postMessage(payload);
        } catch (error) {}
      }

      function lookup() {
        if (lookupSent) { return; }
        if (!passwordFields().length) { return; }
        lookupSent = true;
        notify('lookup');
      }

      function onSubmit(event) {
        var form = event && event.target;
        if (!form || !form.querySelectorAll) { return; }
        var passwordField = Array.prototype.filter.call(
          form.querySelectorAll('input[type="password"]'),
          isVisible
        )[0];
        if (!passwordField || !passwordField.value) { return; }
        var usernameField = usernameFieldFor(passwordField);
        var username = usernameField && usernameField.value ? usernameField.value : '';
        var key = username + '\\n' + passwordField.value;
        if (key === lastSubmitKey) { return; }
        lastSubmitKey = key;
        notify('submit', { username: username, password: passwordField.value });
      }

      function setValue(element, value) {
        if (!element) { return; }
        var prototype = element.constructor && element.constructor.prototype;
        var descriptor = prototype ? Object.getOwnPropertyDescriptor(prototype, 'value') : null;
        if (descriptor && descriptor.set) {
          descriptor.set.call(element, value);
        } else {
          element.value = value;
        }
        element.dispatchEvent(new Event('input', { bubbles: true }));
        element.dispatchEvent(new Event('change', { bubbles: true }));
      }

      function fill(username, password) {
        var passwordField = passwordFields()[0];
        if (!passwordField) { return false; }
        var usernameField = usernameFieldFor(passwordField);
        if (usernameField) { setValue(usernameField, username || ''); }
        setValue(passwordField, password || '');
        return true;
      }

      window.__cfCredentialFill = fill;
      document.addEventListener('submit', onSubmit, true);
      document.addEventListener('focusin', function(event) {
        if (event.target && (event.target.type || '').toLowerCase() === 'password') {
          lookup();
        }
      }, true);
      document.addEventListener('DOMContentLoaded', lookup);
      window.addEventListener('load', lookup);
      window.setTimeout(lookup, 800);
      window.setTimeout(lookup, 2500);
      try {
        new MutationObserver(function() {
          if (passwordFields().length) { lookup(); }
        }).observe(document.documentElement, { childList: true, subtree: true });
      } catch (error) {}
    })();
    """
}
