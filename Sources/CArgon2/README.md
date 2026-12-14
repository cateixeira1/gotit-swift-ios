# Argon2 (implementação de referência)

Cópia de https://github.com/P-H-C/phc-winner-argon2 (commit f57e61e19229e23c4445b85494dbf7c07de721cb,
25/06/2021), a mesma do cofre do Prumo PDF para iPhone. Licença CC0 1.0 ou Apache 2.0 (LICENSE). Só os
arquivos da versão de referência (`ref.c`, sem SSE), compilados com `ARGON2_NO_THREADS` (o cofre usa 1 via).
Usada pelo cofre do Got It! para transformar a senha em chave (Argon2id, RFC 9106), como o `cryptography` no
Got It! para Windows. O CryptoKit não tem Argon2. Nenhum arquivo foi alterado.
