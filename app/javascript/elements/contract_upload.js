export class ContractProgress extends HTMLElement {
  connectedCallback () {
    this.timer = setTimeout(() => window.location.reload(), 5000)
  }

  disconnectedCallback () {
    clearTimeout(this.timer)
  }
}

export class ContractUpload extends HTMLElement {
  connectedCallback () {
    this.form = this.querySelector('form')
    this.form.addEventListener('submit', this.upload)
  }

  disconnectedCallback () {
    this.form.removeEventListener('submit', this.upload)
  }

  upload = async (event) => {
    const file = this.form.elements.archive.files[0]
    const chunk = Number(this.dataset.chunk)
    if (!file || file.size <= chunk) return

    event.preventDefault()
    if (this.busy) return
    this.busy = true

    const submit = this.querySelector('[type="submit"]')
    const message = this.querySelector('[role="status"]')
    const progress = this.querySelector('progress')
    submit.disabled = true
    message.textContent = 'Preparing upload…'
    progress.hidden = false
    progress.max = file.size
    progress.value = 0

    try {
      const sample = new Blob([JSON.stringify([file.name, file.lastModified, file.size]), file.slice(0, 65536), file.slice(-65536)])
      const hash = await crypto.subtle.digest('SHA-256', await sample.arrayBuffer())
      const fingerprint = Array.from(new Uint8Array(hash), n => n.toString(16).padStart(2, '0')).join('')
      const start = await this.send(this.dataset.start, { size: file.size, fingerprint, fallback: this.form.elements.fallback.value })
      let offset = start.offset

      while (offset < file.size) {
        progress.value = offset
        message.textContent = 'Uploading ' + Math.floor(100 * offset / file.size) + '%. Keep this tab open until upload finishes.'
        const next = await this.send(start.part, { offset, file: file.slice(offset, offset + chunk) })
        if (!(next.offset > offset)) throw new Error('Upload paused.')
        offset = next.offset
      }

      progress.value = file.size
      message.textContent = 'Upload complete. Checking envelopes…'
      window.location.assign(start.status)
    } catch (error) {
      message.textContent = error.userMessage || 'Upload interrupted. Open Import contracts through Studio and select the same ZIP to resume.'
      this.busy = false
      submit.disabled = false
    }
  }

  async send (url, fields) {
    const body = new FormData()
    Object.entries(fields).forEach(([key, value]) => body.append(key, value))
    const headers = { Accept: 'application/json', 'X-CSRF-Token': document.querySelector('meta[name="csrf-token"]')?.content || '' }

    for (let attempt = 0; ; attempt++) {
      try {
        const response = await fetch(url, { method: 'POST', headers, body, redirect: 'error' })
        if (response.ok) return await response.json()

        const error = new Error('Upload failed.')
        if (response.status === 422) error.userMessage = (await response.json()).error
        throw error
      } catch (error) {
        if (attempt >= 3 || error.userMessage) throw error

        await new Promise(resolve => setTimeout(resolve, 1000 * 2 ** attempt))
      }
    }
  }
}
