# app-gitops

Português · [English](README.md)

Aplicações, entregues pelo Argo CD. Tudo o que estende o cluster fica no
[`platform-gitops`](https://github.com/gulinux86/platform-gitops); o próprio cluster,
no [`eks-terraform`](https://github.com/gulinux86/eks-terraform).

## O que este repositório pode fazer

O Argo CD o sincroniza sob o `AppProject` `apps`, que pertence ao Terraform:

| | Permitido |
|---|---|
| Destino | namespaces que casam com `app-*` |
| Recursos | só os de namespace — nada de Namespace, CRD ou ClusterRole(Binding) |

Assim, uma aplicação daqui não consegue criar o próprio namespace, entrar no mesh ou
se ligar ao gateway por conta própria. Essas são decisões da plataforma, tomadas em
`platform-gitops/tenants/`: um arquivo curto por aplicação em `registry/`, a partir
do qual a plataforma gera o `Namespace` dela (com os labels de mesh, gateway e
segredos) e a `Application`, que aponta de volta para cá.

```
platform-gitops/tenants/registry/sim.yaml  Namespace app-sim + Application
        │
        ▼
app-gitops/charts/service/                Deployment, Service, PDB, HTTPRoute
          + apps/sim/values.yaml          o que é próprio da aplicação
          + apps/sim/manifests/           o que não for um serviço
```

Adicionar uma aplicação são, portanto, duas mudanças: os valores dela aqui e o
arquivo dela em `platform-gitops/tenants/registry/`. Ler segredos não acrescenta nada
além de `secrets: true` lá — sem Terraform.

O código fica no repositório próprio da aplicação, que faz build e release pelo
`service-release` do ci-templates (veja [Releases](#releases)). A referência é o
[`hello-api`](https://github.com/gulinux86/hello-api): o repositório de código,
`apps/hello-api/values.yaml` aqui e `tenants/registry/hello-api.yaml` lá.

## `charts/service` — o formato que todo serviço recebe

Um serviço HTTP atrás do gateway da plataforma. A aplicação declara imagem, porta,
rota e recursos; o chart fornece aquilo de que um upgrade do EKS depende, as coisas
fáceis de esquecer que só aparecem como requisições com erro durante a troca de nós:

| Padrão | Por quê |
|---|---|
| 3 réplicas, PDB `maxUnavailable: 1`, `unhealthyPodEvictionPolicy: AlwaysAllow` | um drain sempre deixa duas atendendo; um pod travado nunca prende o nó |
| HPA por CPU, 3–6 réplicas a 70% do request; reduz um pod por minuto depois de cinco minutos calmos | a carga é absorvida sem mudar os valores; o Deployment não leva `replicas`, então o Argo CD nunca desfaz um scale-up |
| Espalhado entre nós (obrigatório) e zonas (preferencial), contando só o ReplicaSet atual | o drain de um nó nunca leva todas as réplicas |
| Só nós do Karpenter | o node group de sistema roda a plataforma e troca primeiro; as aplicações mudam por último |
| Readiness a cada 2s, depois de 25s; `preStop` com sleep de 10s | um pod novo espera o ztunnel do nó; um que está terminando sai dos endpoints antes de parar de atender |
| Rollout `maxUnavailable: 0`, `minReadySeconds: 5` | atualizações nunca ficam abaixo do número de réplicas |
| Não root, sistema de arquivos raiz somente leitura, sem capabilities | diretórios graváveis são declarados (`writableDirs`) |

O `values.schema.json` e os templates recusam o que quebraria isso, na renderização —
antes de o Argo CD aplicar qualquer coisa: menos de duas réplicas, imagem sem digest,
request de memória diferente do limit, um `preStop` que o grace period cortaria, rota
faltando.

Um serviço novo:

```yaml
# apps/orders/values.yaml
image: ghcr.io/example/orders:1.4.0@sha256:<digest>
port: 8080
route:
  path: /orders
resources:
  requests: { cpu: 100m, memory: 128Mi }
  limits: { memory: 128Mi }
```

e o tenant dele, `platform-gitops/tenants/registry/orders.yaml`:

```yaml
name: orders
team: checkout
gateway: true
secrets: true     # só se ele lê segredos; veja abaixo
```

A CI o renderiza no pull request (veja [CI](#ci)); para conferir antes do push:

```bash
helm template orders charts/service -f apps/orders/values.yaml -n app-orders
```

### Rotas e health checks

Mais caminhos para o mesmo serviço vão em `route.additionalPaths`; cada um vira uma
regra própria do único HTTPRoute, com o mesmo rewrite. As probes são do pod, não de um
caminho — por qualquer caminho que a requisição chegue, a mesma `readiness` e a mesma
`liveness` decidem se o pod a recebe:

```yaml
route:
  path: /orders
  additionalPaths: [/orders-v2]
port: 8080
readiness:
  path: /ready
liveness:
  path: /live
```

Todo caminho precisa estar livre no gateway: a CI recusa duas rotas disputando um.
No Backstage, "Rotas e health checks" escreve estes campos.

### Variáveis de ambiente

Configuração simples — não segredos — vai em `env`, como num Deployment:

```yaml
env:
  - name: LOG_LEVEL
    value: debug
```

No Backstage, "Variável de ambiente" adiciona, altera ou remove uma. Os valores ficam
no Git: qualquer coisa sensível vai em `secrets`, abaixo.

### Segredos

Um valor do AWS Secrets Manager chega ao container como variável de ambiente:

```yaml
# apps/orders/values.yaml
secrets:
  - env: DB_PASSWORD
    key: apps/orders/db
    property: password      # um campo de um segredo JSON; omita para um simples
```

O chart gera um `ExternalSecret` pelo `ClusterSecretStore` `aws` e acrescenta o Secret
resultante ao container com `envFrom`. Nada do valor está no Git; o que fica aqui é só
onde ele mora.

Uma aplicação lê apenas `apps/<aplicação>/*`: é tudo o que o cluster admite para o
namespace dela (uma admission policy no platform-gitops), e o chart recusa qualquer
outra chave antes de chegar ao cluster. O tenant precisa de `secrets: true` no
platform-gitops; sem Terraform. O valor em si é criado no Secrets Manager — pelo
Terraform, para infraestrutura que ele provisiona, ou à mão:

```bash
aws secretsmanager create-secret --name apps/orders/db \
  --secret-string '{"password":"..."}'
```

Um segredo rotacionado na AWS chega ao Secret em até `secretsRefreshInterval` (1h), e
a um container em execução no próximo restart.

### Releases

O repositório próprio de uma aplicação faz o build da imagem com o workflow
[`service-release`](https://github.com/gulinux86/ci-templates#service-release) do
ci-templates. A cada push na `main` dele, faz build, scan e envia a imagem para o ECR
(`apps/<app>`, criado no primeiro push), e então abre aqui um pull request que muda
uma linha — `image:` em `apps/<app>/values.yaml` — para o novo digest. A CI abaixo o
valida como qualquer outra mudança, inclusive lendo a imagem de volta do ECR; fazer o
merge é o deploy. Um release mais novo fecha os pull requests de release mais antigos
do mesmo serviço.

Então `image:` é a única linha daqui que um pipeline escreve. Todo o resto de um
arquivo de valores é revisado por pessoas.

## `apps/hello-api` — serviço de referência

O menor serviço que faz o caminho inteiro: código em
[`gulinux86/hello-api`](https://github.com/gulinux86/hello-api), publicado pelo
`service-release` no ECR, fixado aqui pelos pull requests do pipeline dele, servido em
`/hello`. O arquivo de valores tem duas linhas — imagem e rota; todo o resto são os
padrões do chart. Um serviço novo começa copiando-o.

## `apps/sim` — teste de disrupção

Um workload feito para sobreviver a disrupções voluntárias, mais um gerador de carga
que prova que sobreviveu. Existe para mostrar que um upgrade do EKS, um drift ou uma
consolidação do Karpenter é transparente para uma aplicação preparada para isso.

É o `charts/service` com a imagem, a porta e a rota `/sim` do podinfo
(`apps/sim/values.yaml`) — cada linha da tabela acima, nada a mais. O atraso de 25s
na readiness veio daqui: o primeiro teste de disrupção perdeu seis requisições para
pods Ready antes do ztunnel do nó. O `loadgen` (`apps/sim/manifests/`) manda
requisições pelo gateway da plataforma, para que uma disrupção apareça como
requisições com erro.

Acompanhe durante um upgrade:

```bash
kubectl -n app-sim logs deploy/loadgen -f          # ok/fail a cada 10s
kubectl -n app-sim get pods -o wide -w             # pods mudando de nó
kubectl get nodes -L karpenter.sh/nodepool,karpenter.sh/capacity-type
```

Uma troca transparente é uma com `fail=0` do começo ao fim. O próprio `loadgen` roda no
node group de sistema, então ele é substituído uma vez enquanto esse grupo troca, e os
contadores recomeçam. O `logs -f` termina junto com o pod antigo; rode de novo para
seguir o novo.

O `loadgen` é a visão ao vivo, de dentro do cluster, pelo Service do gateway. A medição
oficial é a probe do próprio `eks-upgrade` no `eks-terraform`: um loop no bastion
pedindo `/sim/` pelo ALB interno — o caminho de um cliente — durante toda a execução,
reportado por fase no resumo da execução. Ela não reinicia quando um node group troca.
No ensaio de hml 1.35 → 1.36: 6.826 requisições, nenhuma com erro. Renomear esta rota
exige mudar também o input `probe-path` daquele workflow.

## Regras

As mesmas do repositório da plataforma: nada de `kind: Secret` (o repositório é
público), nada de `type: LoadBalancer` ou `Ingress` (um load balancer criado por
controller nunca entra no state do Terraform), e toda imagem fixada por digest.

## CI

`.github/workflows/ci.yml` roda em todo pull request para a `main`, sem filtro de
caminhos, para que cada job possa ser um check obrigatório:

| Job | O que o faz falhar |
|---|---|
| `validate` | um arquivo de valores que o schema ou as guardas do chart recusam (`helm lint --strict`, `helm template`); um objeto que os schemas do Kubernetes ou dos CRDs recusam (`kubeconform -strict`); um Secret, Ingress ou Service LoadBalancer; uma imagem não fixada por digest; dois HTTPRoutes no mesmo caminho; uma imagem que o registry não tem; uma imagem que roda com usuário nomeado ou root sem `runAsUser` definido |
| `diff` | nada — ele comenta no pull request o diff renderizado contra a `main`, para a revisão ver o que o Argo CD vai aplicar |
| `lint` | actionlint nos workflows, shellcheck nos scripts |

Releases e namespaces seguem a estrutura: `apps/<app>/values.yaml` é o release `<app>`
em `app-<app>`; `apps/<app>/<svc>/values.yaml` é o release `<app>-<svc>` no mesmo
namespace. O tenant no `platform-gitops` precisa usar os mesmos nomes; a CI dele
confere.

Os mesmos checks localmente (helm e PyYAML; `--registry` também precisa do
[crane](https://github.com/google/go-containerregistry/tree/main/cmd/crane)):

```bash
./scripts/ci/render.sh /tmp/rendered
python3 scripts/ci/check.py /tmp/rendered --registry
```

Imagens no ECR da conta são lidas com o segredo `ECR_READ_ROLE_ARN` (bootstrap do
eks-terraform, output `ecr_read_role_arn`), assumido via OIDC: o job `validate` faz o
login do crane antes de o `--registry` lê-las. Localmente, faça o login do crane você
mesmo: `aws ecr get-login-password | crane auth login <registry> -u AWS --password-stdin`.
