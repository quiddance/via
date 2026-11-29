// Run with a Node executable inside a disposable .app selected in Blocked Apps.
// Before VPN: replies; during VPN: no replies; after disconnect: new requests recover.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const dgram = require('node:dgram');
const http = require('node:http');
assert(process.execPath.includes('.app/Contents/'), 'Use an executable inside the selected test app');

const agent = new http.Agent({keepAlive: true});
const udp = dgram.createSocket('udp4');
const transactions = new Set();
const report = (kind, result) => console.log(JSON.stringify({time: new Date().toISOString(), kind, result}));
udp.on('error', error => report('UDP error', error.code));
udp.on('message', message => {
    assert(message.length >= 20);
    assert.equal(message.readUInt16BE(0), 0x101);
    const id = message.subarray(8, 20).toString('hex');
    assert(transactions.has(id));
    transactions.delete(id);
    report('UDP reply', 'received');
});

function probe() {
    const request = http.get('http://1.1.1.1/cdn-cgi/trace', {agent, timeout: 2000}, response => {
        let size = 0;
        response.on('data', data => size += data.length);
        response.on('end', () => report(request.reusedSocket ? 'Existing TCP reply' : 'New TCP reply', {status: response.statusCode, bytes: size}));
        response.on('error', error => report('TCP response error', error.code));
    });
    request.on('timeout', () => request.destroy(new Error('timeout')));
    request.on('error', error => report('TCP error', error.code || error.message));

    const transaction = crypto.randomBytes(12);
    if (transactions.size >= 100) transactions.clear();
    transactions.add(transaction.toString('hex'));
    const packet = Buffer.alloc(20);
    packet.writeUInt16BE(1, 0);
    packet.writeUInt32BE(0x2112a442, 4);
    transaction.copy(packet, 8);
    udp.send(packet, 19302, 'stun.l.google.com');
}
probe();
const timer = setInterval(probe, 3000);
setTimeout(() => { clearInterval(timer); udp.close(); agent.destroy(); }, 15 * 60 * 1000);
