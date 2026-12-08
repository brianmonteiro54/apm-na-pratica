// Interface da loja. Sem framework de propósito: o que importa aqui é a
// telemetria do lado do servidor, não a página.
//
// O resultado de cada cenário aparece como TRÁFEGO: uma barra por requisição,
// altura pela duração e cor pela faixa. É o mesmo desenho que o histograma do
// slide 12, montado ao vivo.

const CAMPOS = ['pagamento_lento_ms', 'pagamento_erro_pct', 'n1_itens',
                'cauda_pct', 'buraco_pct'];

// Faixas em milissegundos, medidas do navegador. O caminho direto fica abaixo
// de 450ms mais a latência da rede; quem pega o buraco soma meio segundo.
const FAIXAS = [
  { ate: 450,      classe: 'direto', nome: 'caminho direto' },
  { ate: 1100,     classe: 'buraco', nome: 'com o buraco' },
  { ate: Infinity, classe: 'cauda',  nome: 'cauda' },
];

let baseRede = 0;

function faixaDe(ms) {
  const t = Math.max(0, ms - baseRede);
  return FAIXAS.find(f => t < f.ate);
}

function percentil(ordenados, q) {
  if (!ordenados.length) return 0;
  return ordenados[Math.min(ordenados.length - 1, Math.floor(q * ordenados.length))];
}

async function chamar(rota, metodo) {
  const inicio = performance.now();
  let status = 0, corpo = '';
  try {
    const r = await fetch(rota, {
      method: metodo,
      headers: { 'content-type': 'application/json' },
      body: metodo === 'POST' ? '{}' : undefined,
    });
    status = r.status;
    corpo = await r.text();
  } catch (e) {
    corpo = 'falhou: ' + e.message;
  }
  return { ms: performance.now() - inicio, status, corpo };
}

// ---------------------------------------------------------------- desenho
function desenhar(saida, amostras, rota, encerrado) {
  const el = document.getElementById(saida);
  const tempos = amostras.map(a => a.ms).sort((x, y) => x - y);
  const maximo = Math.max(...tempos, 1);
  const erros = amostras.filter(a => a.status === 0 || a.status >= 400).length;

  const barras = amostras.map(a => {
    const altura = Math.max(4, Math.round((a.ms / maximo) * 100));
    const ruim = a.status === 0 || a.status >= 400;
    const classe = ruim ? 'erro' : faixaDe(a.ms).classe;
    return `<i class="${classe}" style="height:${altura}%" title="${Math.round(a.ms)}ms · HTTP ${a.status}"></i>`;
  }).join('');

  const contagem = {};
  amostras.forEach(a => {
    const chave = (a.status === 0 || a.status >= 400) ? 'erro' : faixaDe(a.ms).classe;
    contagem[chave] = (contagem[chave] || 0) + 1;
  });
  const legenda = Object.entries(contagem)
    .map(([k, v]) => {
      const nome = k === 'erro' ? 'com erro' : FAIXAS.find(f => f.classe === k).nome;
      return `<span class="lg ${k}">${nome}: <b>${v}</b></span>`;
    })
    .join('');

  el.classList.add('tem');
  el.innerHTML = `
    <div class="trafego">${barras}</div>
    <div class="numeros">
      <span><b>${amostras.length}</b> ${amostras.length === 1 ? 'requisição' : 'requisições'}</span>
      <span>p50 <b>${Math.round(percentil(tempos, 0.5))}ms</b></span>
      <span>p95 <b>${Math.round(percentil(tempos, 0.95))}ms</b></span>
      <span>máximo <b>${Math.round(tempos[tempos.length - 1])}ms</b></span>
      ${erros ? `<span class="ruim">${erros} com erro</span>` : '<span class="bom">sem erro</span>'}
      ${encerrado ? '' : '<span class="rodando">gerando...</span>'}
    </div>
    <div class="legenda">${legenda}
      <span class="dica">${encerrado ? 'agora procure no New Relic, abaixo' : ''}</span>
    </div>
    <div class="corpo">${rota} · ${amostras[amostras.length - 1].corpo.slice(0, 120)}</div>`;
}

// ---------------------------------------------------------------- disparo
async function disparar(botao) {
  const { rota, metodo = 'GET', saida, vezes } = botao.dataset;
  const total = Number(vezes || 1);
  const botoes = botao.closest('.row').querySelectorAll('button');
  botoes.forEach(b => { b.disabled = true; });

  const amostras = [];
  for (let i = 0; i < total; i++) {
    amostras.push(await chamar(rota, metodo));
    desenhar(saida, amostras, rota, i === total - 1);
  }
  botoes.forEach(b => { b.disabled = false; });
}

// ---------------------------------------------------------------- cenário
function escreverEstado(dados, extra) {
  const el = document.getElementById('s5');
  CAMPOS.forEach(c => { document.getElementById(c).value = dados[c]; });
  const ligado = dados.pagamento_lento_ms > 0 || dados.pagamento_erro_pct > 0;
  if (!el.classList.contains('tem') || extra) {
    el.classList.add('tem');
    el.innerHTML = `<div class="estado ${ligado ? 'ligado' : ''}">
      ${ligado ? 'dependência degradada' : 'tudo normal'} ·
      atraso <b>${dados.pagamento_lento_ms}ms</b> ·
      erro <b>${dados.pagamento_erro_pct}%</b> ·
      cauda <b>${dados.cauda_pct}%</b> ·
      buraco <b>${dados.buraco_pct}%</b>
      ${extra ? '<br>' + extra : ''}
    </div>`;
  }
}

async function enviarCenario(corpo, botao, extra) {
  botao.disabled = true;
  try {
    const r = await fetch('/_cenario', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(corpo),
    });
    const dados = await r.json();
    escreverEstado(dados.cenario, extra);
  } catch (e) {
    document.getElementById('s5').textContent = 'falhou: ' + e.message;
  }
  botao.disabled = false;
}

// ---------------------------------------------------------------- ligações
document.querySelectorAll('button[data-rota]').forEach(botao => {
  botao.addEventListener('click', () => disparar(botao));
});

document.getElementById('aplicar').addEventListener('click', ev => {
  const corpo = {};
  CAMPOS.forEach(c => { corpo[c] = Number(document.getElementById(c).value); });
  enviarCenario(corpo, ev.target, 'agora gere tráfego e siga a lista abaixo');
});

document.getElementById('preset').addEventListener('click', ev => {
  enviarCenario({ pagamento_lento_ms: 1500, pagamento_erro_pct: 25 }, ev.target,
                'preset da aula aplicado · gere as 40 requisições');
});

document.getElementById('restaurar').addEventListener('click', ev => {
  enviarCenario({ restaurar: true }, ev.target, 'cenário restaurado');
});

document.querySelectorAll('.passo').forEach(p => {
  p.addEventListener('click', () => {
    document.getElementById(p.dataset.ir).scrollIntoView({ behavior: 'smooth', block: 'start' });
  });
});

// copiar a consulta com um clique: no New Relic basta colar em "Query your data"
document.querySelectorAll('.nrql').forEach(q => {
  q.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(q.dataset.copiar);
      q.classList.add('copiado');
      setTimeout(() => q.classList.remove('copiado'), 1600);
    } catch (e) { /* sem permissão de área de transferência */ }
  });
});

// ---------------------------------------------------------------- início
(async () => {
  // Mede a latência da rede com a rota mais leve, para as faixas descontarem.
  const amostras = [];
  for (let i = 0; i < 3; i++) amostras.push((await chamar('/health', 'GET')).ms);
  baseRede = Math.round(Math.min(...amostras));
  document.querySelectorAll('.base').forEach(e => { e.textContent = baseRede; });

  try {
    const d = await (await fetch('/_estado')).json();
    escreverEstado(d.cenario);
    const rodape = document.querySelector('footer');
    rodape.insertAdjacentHTML('afterbegin',
      `<div class="nota">Servindo do pod <code>${d.pod}</code> ·
       latência desta rede até a loja: <b>${baseRede}ms</b>, já descontada nas faixas.</div>`);
  } catch (e) { /* segue sem o estado */ }
})();
