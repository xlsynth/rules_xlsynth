-- SPDX-License-Identifier: Apache-2.0
import Delay.Expected

def Spec.Holds (run : (Nat → Interface.Input) → Nat → Interface.Output) : Prop :=
  ∀ xs, (run xs 0).out = Delay.initial ∧
    ∀ t, (run xs (t + 1)).out = (Interface.encodeInput (xs t)).op
