import { randomUUID } from 'node:crypto'
import { createServer } from 'node:http'

const message = 'First edit'
const started = randomUUID()
createServer((_request, response) => {
  response.writeHead(200, { 'Content-Type': 'application/json' })
  response.end(JSON.stringify({ message, started, pid: process.pid }))
}).listen(5173, '0.0.0.0')
