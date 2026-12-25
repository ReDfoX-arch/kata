import { useState } from 'react';
import { UserCircle, Lock, AlertCircle } from 'lucide-react';
import { supabase } from '../lib/supabase';

export default function ProfileSetup({ onComplete }: { onComplete: () => void }) {
  const [mode, setMode] = useState<'new' | 'login'>('new');
  const [name, setName] = useState('');
  const [pin, setPin] = useState('');
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(false);

  const handleSubmit = async () => {
    if (name.trim().length < 2) {
      setError("Il nome deve avere almeno 2 caratteri.");
      return;
    }
    if (pin.length < 4) {
      setError("Inserisci un PIN di almeno 4 numeri/caratteri.");
      return;
    }
    
    setLoading(true);
    setError('');
    const upperUsername = name.toUpperCase().trim();

    try {
      // Ensure we have a real authenticated Supabase Auth session
      const { data: sessionData } = await supabase.auth.getSession();
      if (!sessionData.session) {
        const { error: authError } = await supabase.auth.signInAnonymously();
        if (authError) throw authError;
      }

      if (mode === 'new') {
        const { data: user, error: registerError } = await supabase
          .rpc('register_user', {
            p_username: upperUsername,
            p_pin: pin
          });

        if (registerError) {
          if (registerError.message?.includes('USERNAME_TAKEN')) {
            setError("⚠️ Questo nome è già in uso! Scegline un altro o fai l'accesso se è il tuo.");
            setLoading(false);
            return;
          }
          throw registerError;
        }

        localStorage.setItem('kata_profile', JSON.stringify({
          username: user.username,
          userId: user.secret_id,
          avatar: user.avatar || null,
          isAdmin: user.is_admin === true
        }));
        onComplete();

      } else {
        // --- MODALITÀ ACCESSO ---
        const { data: user, error: loginError } = await supabase
          .rpc('login_user', {
            p_username: upperUsername,
            p_pin: pin
          });

        if (loginError) throw loginError;

        if (!user) {
          setError("❌ Nome o PIN errati. Riprova.");
          setLoading(false);
          return;
        }

        localStorage.setItem('kata_profile', JSON.stringify({
          username: user.username,
          userId: user.secret_id,
          avatar: user.avatar || null,
          isAdmin: user.is_admin === true
        }));
        onComplete();
      }
    } catch (err: any) {
      console.error(err);
      setError("Si è verificato un errore col database.");
    }
    setLoading(false);
  };

  return (
    <div className="min-h-screen bg-slate-50 flex flex-col items-center justify-center p-6 fixed inset-0 z-[100]">
      <div className="bg-white p-8 rounded-2xl shadow-lg max-w-md w-full text-center space-y-6">
        <div className="flex justify-center">
          <div className="bg-orange-100 p-4 rounded-full">
            <UserCircle size={48} className="text-orange-600" />
          </div>
        </div>
        
        <div>
          <h1 className="text-3xl font-extrabold text-slate-800 mb-2">
            {mode === 'new' ? 'Benvenuto in KATA!' : 'Ciao Capo!'}
          </h1>
          <p className="text-slate-500 text-sm">
            {mode === 'new' 
              ? 'Scegli un Nickname unico e un PIN per proteggere le tue recensioni.' 
              : 'Inserisci il tuo Nickname e il tuo PIN per sincronizzare questo dispositivo.'}
          </p>
        </div>

        {error && (
          <div className="bg-red-50 text-red-700 p-3 rounded-lg flex items-start gap-2 text-sm text-left font-bold">
            <AlertCircle size={18} className="mt-0.5 shrink-0" />
            <span>{error}</span>
          </div>
        )}

        <div className="space-y-4 text-left">
          <div>
            <label className="block font-bold text-slate-700 uppercase tracking-wide text-xs mb-1">
              Il tuo Nickname
            </label>
            <input 
              type="text" 
              placeholder="Es. KebabLover69"
              value={name}
              onChange={(e) => setName(e.target.value)}
              className="w-full p-3 bg-slate-50 border border-slate-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-orange-500 uppercase font-bold"
            />
          </div>

          <div>
            <label className="block font-bold text-slate-700 uppercase tracking-wide text-xs mb-1 flex items-center gap-1">
              <Lock size={14} /> PIN di Sicurezza
            </label>
            <input 
              type="password" 
              maxLength={4}
              placeholder="Es. 1234"
              inputMode="numeric"
              value={pin}
              onChange={(e) => setPin(e.target.value)}
              className="w-full p-3 bg-slate-50 border border-slate-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-orange-500 font-bold tracking-widest text-center text-xl"
            />
          </div>
        </div>

        <button 
          onClick={handleSubmit}
          disabled={loading || name.trim().length < 2 || pin.length < 4}
          className="w-full py-4 rounded-xl font-bold text-white bg-orange-600 hover:bg-orange-700 disabled:bg-slate-300 transition-all text-lg shadow-md flex items-center justify-center gap-2"
        >
          {loading ? 'Attendere...' : (mode === 'new' ? 'Crea Profilo' : 'Accedi')}
        </button>

        <button 
          onClick={() => {
            setMode(mode === 'new' ? 'login' : 'new');
            setError('');
            setPin('');
          }}
          className="text-sm font-bold text-slate-500 hover:text-orange-600 transition-colors"
        >
          {mode === 'new' 
            ? 'Hai già un profilo? Clicca qui per accedere.' 
            : 'Non hai un profilo? Creane uno nuovo.'}
        </button>
      </div>
    </div>
  );
}