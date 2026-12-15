export default class extends HTMLElement {
  connectedCallback () {
    this.form = this.closest('form')
    this.toggle = this.querySelector('input')
    this.form.addEventListener('change', this.update)
    this.update()
  }

  disconnectedCallback () {
    this.form.removeEventListener('change', this.update)
  }

  update = (event) => {
    const boxes = Array.from(this.form.querySelectorAll('input[name="contracts[]"]'))

    if (event?.target === this.toggle) {
      boxes.forEach(box => { box.checked = this.toggle.checked })
    }

    const selected = boxes.filter(box => box.checked).length

    this.toggle.indeterminate = selected > 0 && selected < boxes.length
    this.toggle.checked = selected > 0 && selected === boxes.length
    this.querySelector('span').textContent = selected ? `${selected} selected` : ''
    const submit = this.form.querySelector('button[type="submit"]')

    if (submit) submit.disabled = !selected
  }
}
