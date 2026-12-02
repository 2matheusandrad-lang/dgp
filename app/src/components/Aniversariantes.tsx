// Aniversariantes do painel (versão 1.7): só dia e mês, sem idade; cada usuário vê as OMEs que já enxerga.
import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useAuth } from '../lib/auth';
import { useConsulta } from '../lib/consulta';
import { hojeISO, rpc } from '../lib/util';

const MESES = ['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto', 'setembro', 'outubro', 'novembro', 'dezembro'];
const SEMANA = ['dom', 'seg', 'ter', 'qua', 'qui', 'sex', 'sáb'];
const diaExtenso = (iso: string) => `${Number(iso.slice(8)) === 1 ? '1º' : Number(iso.slice(8))} de ${MESES[Number(iso.slice(5, 7)) - 1]}`;
const diaCurto = (iso: string) => `${SEMANA[new Date(iso + 'T12:00').getDay()]} ${iso.slice(8)}/${iso.slice(5, 7)}`;

export default function Aniversariantes() {
  const { escopo } = useAuth();
  const nav = useNavigate();
  const [semana, setSemana] = useState(false);
  const hoje = hojeISO();
  const { dados, erro } = useConsulta(`aniv|${escopo}|${semana ? 7 : 0}|${hoje}`,
    () => rpc<any[]>('aniversariantes', { p_dias: semana ? 7 : 0, p_ome: escopo }), 600_000);
  if (erro) return null;     // banco ainda sem a 1.7: o painel segue sem o quadro
  const lista = dados || [];
  const dias = [...new Set(lista.map((a) => a.dia as string))];
  return (
    <section className="aniversariantes" aria-label="Aniversariantes">
      <header>
        <h3>{semana ? 'Aniversariantes dos próximos 7 dias' : `Aniversariantes de hoje · ${diaExtenso(hoje)}`}</h3>
        <button type="button" className="link" onClick={() => setSemana(!semana)}>{semana ? 'só hoje' : 'próximos 7 dias'}</button>
      </header>
      {!dados ? <p className="nota">…</p> : !lista.length ? <p className="nota">{semana ? 'Ninguém faz aniversário nos próximos 7 dias.' : 'Ninguém faz aniversário hoje.'}</p> : (
        dias.map((d) => (
          <div key={d} className="aniv-dia">
            {semana && <span className="aniv-data">{d === hoje ? 'hoje' : diaCurto(d)}</span>}
            <ul>
              {lista.filter((a) => a.dia === d).map((a) => (
                <li key={a.militar_id}>
                  <button type="button" onClick={() => nav(`/militar/${a.militar_id}`)} title={a.nome}>
                    <span className="aniv-posto">{a.posto}</span> {a.nome_guerra || a.nome}{!escopo && <span className="aniv-ome">{a.ome_sigla}</span>}
                  </button>
                </li>
              ))}
            </ul>
          </div>
        ))
      )}
    </section>
  );
}
