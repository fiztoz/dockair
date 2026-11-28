import { message } from './message.js'

const heading = document.querySelector('#message')
heading.textContent = message

if (import.meta.hot) {
  import.meta.hot.accept('./message.js', updated => {
    if (updated) heading.textContent = updated.message
  })
}
