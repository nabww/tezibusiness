import { motion } from 'framer-motion'
import { CountUp, EASE, Reveal, spring, VIEWPORT } from '../lib/motion.jsx'

const SPECS = [
  ['Payments', 'M-Pesa STK push via Daraja, confirmed at the till'],
  ['Loyalty', 'Points earned and redeemed on every sale'],
  ['Butchery', 'Shared stock pools from live slaughter'],
  ['Gas', 'Cylinders tracked by brand and weight'],
  ['Reports', 'Sales, stock, cost of goods and overdue accounts in one view'],
  ['Resilience', 'Sells offline, syncs when the connection returns'],
]

export default function Case() {
  return (
    <section className="chapter" id="case" aria-labelledby="case-title">
      <div className="wrap">
        <Reveal as="span" className="tag">Flagship case study</Reveal>
        <Reveal as="h2" id="case-title" delay={0.06} blur>One till.<br />Two businesses.</Reveal>
        <Reveal as="p" className="lede" delay={0.12}>A butchery and a gas-refill business run from a single point of sale, with loyalty points on every sale and M-Pesa payments through Safaricom's Daraja API.</Reveal>

        {/* VIDEO SLOT: add a YouTube/Vimeo embed here once client consent is recorded */}

        <div className="metrics">
          {[[1, 'Till for both businesses'], [2, 'Business lines'], [3, 'Payment methods: cash, M-Pesa, account'], [0, 'Sales lost when the connection drops']].map(([v, l], i) => (
            <Reveal key={l} className="metric" delay={i * 0.08}><div className="v"><CountUp to={v} duration={1.2} delay={0.2 + i * 0.1} /></div><div className="l">{l}</div></Reveal>
          ))}
        </div>

        <motion.div className="specs" initial="hidden" whileInView="show" viewport={VIEWPORT} variants={{ show: { transition: { staggerChildren: 0.07 } } }}>
          {SPECS.map(([b, s]) => (
            <motion.div key={b} className="spec" variants={{ hidden: { opacity: 0, x: -24 }, show: { opacity: 1, x: 0, transition: { x: spring, opacity: { duration: 0.6, ease: EASE } } } }}>
              <b>{b}</b><span>{s}</span>
            </motion.div>
          ))}
        </motion.div>

        <Reveal as="p" className="origin">This is where Tezi started. <span>We understood one business well enough to solve a problem nobody else would take on.</span></Reveal>
      </div>
    </section>
  )
}
