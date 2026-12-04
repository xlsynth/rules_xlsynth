-- SPDX-License-Identifier: Apache-2.0
import Target

theorem Delay.correct : Target.Satisfies := by
  intro q resetData xs
  constructor
  · rfl
  · intro t
    rfl
