import http from 'k6/http';
import { check } from 'k6';

const BASE = __ENV.BASE_URL;
if (!BASE) throw new Error('Defina BASE_URL, por exemplo https://api.solidarytech.vitaolabs.com.br');

// IDs do seed do ngo-service (apps/ngo-service/values-prod.yaml).
const ONGS = [1, 2];

const PARAMS = { timeout: '10s' };
const PARAMS_JSON = { timeout: '10s', headers: { 'Content-Type': 'application/json' } };

export const options = {
  scenarios: {
    trafego: {
      executor: 'constant-arrival-rate',
      rate: 5,
      timeUnit: '1s',
      duration: '24h',
      // 5 por segundo × 10 s de timeout = 50, mais folga. Criados na partida, para não perder chamadas.
      preAllocatedVUs: 60,
      maxVUs: 60,
    },
  },
  discardResponseBodies: true,
  dns: { ttl: '1m', select: 'random', policy: 'preferIPv4' },
  userAgent: 'solidarytech-trafego-sintetico',
};

export default function () {
  const sorteio = Math.random() * 100;
  if (sorteio < 30) listarOngs();
  else if (sorteio < 44) cadastrarVoluntario();
  else if (sorteio < 58) verOng();
  else if (sorteio < 72) doar();
  else if (sorteio < 86) totaisPorCausa();
  else listarDoacoes();
}

function listarOngs() {
  conferir(http.get(`${BASE}/ngos`, PARAMS), 'GET /ngos', 200);
}

// Só o POST: a lista de voluntários é fechada, porque mostra nome e e-mail sem login.
function cadastrarVoluntario() {
  const corpo = JSON.stringify({
    name: 'Tráfego sintético (k6)',
    email: 'trafego-sintetico@example.com',
    ngo_id: sortear(ONGS),
  });
  conferir(http.post(`${BASE}/volunteers`, corpo, PARAMS_JSON), 'POST /volunteers', 201);
}

function verOng() {
  conferir(http.get(`${BASE}/ngos/${sortear(ONGS)}`, PARAMS), 'GET /ngos/{id}', 200);
}

function doar() {
  const corpo = JSON.stringify({
    ngo_id: sortear(ONGS),
    amount: Number((10 + Math.random() * 190).toFixed(2)),
    donor_name: 'Tráfego sintético (k6)',
  });
  conferir(http.post(`${BASE}/donations`, corpo, PARAMS_JSON), 'POST /donations', 201);
}

function totaisPorCausa() {
  conferir(http.get(`${BASE}/totais/causas`, PARAMS), 'GET /totais/causas', 200);
}

function listarDoacoes() {
  conferir(http.get(`${BASE}/donations`, PARAMS), 'GET /donations', 200);
}

function sortear(lista) {
  return lista[Math.floor(Math.random() * lista.length)];
}

function conferir(res, rota, esperado) {
  const ok = check(res, { [`${rota} ${esperado}`]: (r) => r.status === esperado });
  if (!ok) console.warn(`${rota}: esperado ${esperado}, veio ${res.status} ${res.error}`);
}
