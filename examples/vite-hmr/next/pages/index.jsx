import { useState } from 'react'

export default function Home() {
  const [count, setCount] = useState(0)
  return <main>
    <h1>First edit</h1>
    <button onClick={() => setCount(count + 1)}>Count {count}</button>
  </main>
}
