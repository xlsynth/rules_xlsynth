// SPDX-License-Identifier: Apache-2.0

pub enum Op : u1 {
    READ = 0,
    WRITE = 1,
}

pub struct Command { op: Op, data: u8 }
