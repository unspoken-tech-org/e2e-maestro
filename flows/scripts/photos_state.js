// Confere pela API (não pela tela) o que a galeria de fotos da OS fez.
// Roda duas vezes por flow:
//   PHASE=download  a URL assinada que o "Baixar" entregou ao navegador responde 200 com
//                   image/webp (na Web o app abre a URL original numa aba nova: quem grava
//                   o arquivo é o browser, fora do alcance do Maestro). O que se prova é o
//                   contrato do storage — gateway + CORS servindo a imagem à página —, não
//                   que o arquivo foi salvo;
//   PHASE=deleted   a foto excluída saiu da lista, o contador caiu e a trilha de
//                   "Fotos excluídas" registra a categoria e o técnico da exclusão.
// Env:
//   PHOTOS_API_URL  URL loopback da API desta stack (vem de db/scenarios/f2_fotos_os.sh)
//   PHOTOS_API_KEY  chave ADMIN só desta conferência: autenticar com a chave do app
//                   derrubaria a sessão do navegador (token_version)
//   FOTOS_ORDER     id da OS da massa
//   PHOTO_ID        id da foto (PHASE=download)
//   EXPECT_COUNT    fotos confirmadas restantes (PHASE=deleted)
//   EXPECT_CATEGORY categoria da foto excluída: ENTRADA | DEFEITO | PRONTO
//   EXPECT_TECH     nome do técnico que excluiu
function opt(name) {
  var value = globalThis[name]
  return value === undefined || value === null || value === 'undefined' ? '' : String(value)
}

function required(name) {
  var value = opt(name)
  if (!value) throw new Error('photos_state.js: variável ' + name + ' sem valor')
  return value
}

function fail(message) {
  throw new Error('photos_state.js: ' + message)
}

function expectEqual(what, expected, actual) {
  if (String(expected) !== String(actual)) {
    fail(what + ': esperado "' + expected + '", obtido "' + actual + '"')
  }
}

// Cabeçalho sem depender da caixa (OkHttp preserva a do servidor, mas não é contrato).
function header(headers, name) {
  if (!headers) return ''
  if (headers[name] !== undefined && headers[name] !== null) return String(headers[name])
  var keys = Object.keys(headers)
  for (var i = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === name.toLowerCase()) return String(headers[keys[i]])
  }
  return ''
}

var base = required('PHOTOS_API_URL')
var token = http
  .post(base + '/api/auth/token', {
    headers: { 'Content-Type': 'application/json', 'X-API-Key': required('PHOTOS_API_KEY') },
    body: JSON.stringify({ appVersion: 'e2e-photos-check' }),
  })
if (!token.ok) fail('auth -> HTTP ' + token.status)
var headers = {
  'Content-Type': 'application/json',
  Authorization: 'Bearer ' + json(token.body).accessToken,
}

function listing() {
  var response = http.get(base + '/v1/service-orders/' + required('FOTOS_ORDER') + '/photos', {
    headers: headers,
  })
  if (!response.ok) fail('GET fotos -> HTTP ' + response.status + ' ' + response.body)
  return json(response.body)
}

var phase = required('PHASE')

if (phase === 'download') {
  var photoId = Number(required('PHOTO_ID'))
  var photo = listing().items.filter(function (item) { return item.id === photoId })[0]
  if (!photo) fail('foto ' + photoId + ' não está na lista')
  var download = http.get(photo.url)
  if (!download.ok) fail('GET url assinada -> HTTP ' + download.status + ' ' + download.body)
  var contentType = header(download.headers, 'Content-Type').split(';')[0].trim().toLowerCase()
  if (contentType !== 'image/webp') {
    fail(
      'GET url assinada devolveu Content-Type "' + contentType + '" (esperado image/webp); cabeçalhos: ' +
        Object.keys(download.headers || {}).join(',')
    )
  }
  if (header(download.headers, 'Content-Length') !== String(photo.sizeBytes)) {
    fail('GET url assinada devolveu Content-Length diferente de sizeBytes (' + photo.sizeBytes + ')')
  }
  // A miniatura é o que a galeria carrega na grade: mesma origem, mesmo CORS.
  var thumb = http.get(photo.thumbnailUrl)
  if (!thumb.ok) fail('GET miniatura -> HTTP ' + thumb.status)
} else if (phase === 'deleted') {
  var list = listing()
  var deletedId = Number(required('PHOTO_ID'))
  if (list.items.some(function (item) { return item.id === deletedId })) {
    fail('foto ' + deletedId + ' continua na lista')
  }
  expectEqual('count de fotos confirmadas', required('EXPECT_COUNT'), list.count)
  if (!list.deletions || list.deletions.length < 1) fail('nenhuma foto em "Fotos excluídas"')
  var deletion = list.deletions[0]
  expectEqual('categoria da exclusão', required('EXPECT_CATEGORY'), deletion.category)
  var who = deletion.technician ? deletion.technician.name : ''
  expectEqual('técnico da exclusão', required('EXPECT_TECH'), who)
} else {
  fail('PHASE desconhecido "' + phase + '"')
}
