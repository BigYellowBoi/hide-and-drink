import { useEffect, useState } from 'react'
import { supabase } from '../lib/supabase'
import { loadUntilDone } from '../lib/retry'
import { loadQuestionTypes, type QuestionType } from './questionTypes'

/** The city's question types (cached per session); null while loading or without a backend. */
export function useQuestionTypes(city: string): QuestionType[] | null {
  const [types, setTypes] = useState<QuestionType[] | null>(null)
  useEffect(() => {
    if (!supabase) return
    const client = supabase
    return loadUntilDone(() => loadQuestionTypes(client, city), setTypes)
  }, [city])
  return types
}
