const BUTTON_CLASS = 'wrap-to-72';
const FAILED = 'Wrap to 72: could not read the PR from this page.';

function readPage() {
  const number = /\/pulls\/(\d+)/.exec(location.pathname)?.[1];
  const titleInput = document.querySelector('#issue-title-editor input');
  const title = titleInput?.getAttribute('data-old-title') || titleInput?.value;
  const raw = [...document.querySelectorAll('.raw-content')]
    .find((el) => /^issue-\d+-raw$/.test(el.id));
  const titleField = document.querySelector('input[name=merge_title_field]');
  const bodyField = document.querySelector('textarea[name=merge_message_field]');
  if (!number || !title || !raw || !titleField || !bodyField) return null;
  return { number, title, description: raw.textContent, titleField, bodyField };
}

function setField(field, value) {
  field.value = value;
  field.dispatchEvent(new Event('input', { bubbles: true }));
}

async function onClick(status) {
  status.textContent = '';
  const page = readPage();
  if (!page) {
    status.textContent = FAILED;
    return;
  }
  let wrapper;
  try {
    wrapper = await import(new URL('wrap-commit.js?t=' + Date.now(), import.meta.url));
  } catch {
    status.textContent = 'Wrap to 72: could not load the wrapper.';
    return;
  }
  const before = [
    [page.titleField, page.titleField.value],
    [page.bodyField, page.bodyField.value],
  ];
  try {
    const { subject, body, subjectTooLong } = wrapper.buildMessage(page);
    setField(page.titleField, subject);
    setField(page.bodyField, body);
    if (subjectTooLong) {
      const room = wrapper.WIDTH - ` (#${page.number})`.length;
      status.textContent = `Subject is ${wrapper.columns(subject)} columns; shorten the PR title to ${room} or fewer.`;
    }
  } catch {
    for (const [field, value] of before) {
      try {
        setField(field, value);
      } catch {
        // Try restoring both models even if one input dispatch fails.
      }
    }
    status.textContent = 'Wrap to 72: could not build the message.';
  }
}

function sync() {
  const textarea = document.querySelector('textarea[name=merge_message_field]');
  const style = textarea?.form?.querySelector('button[name=do]')?.value;
  const existing = document.querySelector('.' + BUTTON_CLASS);
  if (!textarea || style !== 'squash') {
    existing?.remove();
    return;
  }
  if (existing && existing.previousElementSibling === textarea) return;
  existing?.remove();

  const holder = document.createElement('div');
  holder.className = BUTTON_CLASS + ' tw-mt-2';
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'ui small button';
  button.textContent = 'Wrap to 72';
  const status = document.createElement('span');
  status.className = 'text red tw-ml-2';
  button.addEventListener('click', () => onClick(status));
  holder.append(button, status);
  textarea.after(holder);
}

if (window.config?.pageData?.pullRequestMergeForm) {
  new MutationObserver(sync).observe(document.body, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ['value'],
  });
  sync();
}
