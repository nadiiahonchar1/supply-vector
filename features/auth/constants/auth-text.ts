export const AUTH_TEXT = {
  dialog: {
    title: "Увійти",
    description: "Введіть свої облікові дані, щоб продовжити.",
    email: "Email",
    password: "Пароль",
    submitting: "Вхід...",
    submit: "Увійти",
    emailPlaceholder: "name@example.com",
  },

  userMenu: {
    profile: "Профіль",
    logout: "Вийти",
  },

  validation: {
    email: "Введіть коректну електронну адресу.",
    password: "Введіть пароль.",
  },

  error: {
    unauthorized: "Неавторизований користувач",
    credentials: "Недійсні облікові дані",
    forbidden: "Заборонено",
    invalid: "Неправильна електронна адреса або пароль",
    network:
      "Немає з'єднання із сервером. Перевірте інтернет і спробуйте ще раз.",
    server: "Не вдалося виконати вхід. Спробуйте ще раз.",
  },
} as const;
