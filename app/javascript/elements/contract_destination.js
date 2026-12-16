export default class extends HTMLElement {
  connectedCallback () {
    this.org = this.querySelector('select[name="owner_tenant"]')
    if (!this.org) return

    this.member = this.querySelector('select[name="owner"]')
    this.local = Array.from(this.member.options).slice(1)
    this.org.addEventListener('change', this.update)
  }

  disconnectedCallback () {
    this.org?.removeEventListener('change', this.update)
  }

  update = () => {
    const template = Array.from(this.querySelectorAll('template')).find(el => el.dataset.tenant === this.org.value)
    const options = this.org.value ? (template?.content.children || []) : this.local

    this.member.replaceChildren(this.member.options[0], ...Array.from(options, el => el.cloneNode(true)))
    this.member.selectedIndex = 0
  }
}
