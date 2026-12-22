import { MIN_PASSWORD_LENGTH } from "@/shared/constants";

export const PROFILE_TEXT = {
  page: {
    title: "Обліковий запис",
    description: "Перегляд і налаштування особистого облікового запису",
  },

  profile: {
    title: "Особиста інформація",
    firstName: "Ім'я",
    lastName: "Прізвище",
    email: "Електронна пошта",
    role: "Ролі",
    status: "Статус",
    userId: "Ідентифікатор користувача",
    active: "Активний",
    inactive: "Неактивний",
  },

  roles: {
    superadmin: "Суперадміністратор",
    admin: "Адміністратор",
    manager: "Менеджер",
    operator: "Оператор",
  },

  edit: {
    title: "Особисті дані",
    description: "Оновлення імені та прізвища",
    submit: "Зберегти зміни",
    submitting: "Збереження...",
  },

  password: {
    title: "Безпека облікового запису",
    description: "Зміна пароля для входу в систему",
    current: "Поточний пароль",
    new: "Новий пароль",
    confirm: "Підтвердження нового пароля",
    submit: "Змінити пароль",
    submitting: "Зміна пароля...",
    forceChangeNotice:
      "Ви увійшли з тимчасовим паролем. Для продовження роботи необхідно встановити новий пароль.",
    minimumLength: `Пароль повинен містити щонайменше ${MIN_PASSWORD_LENGTH} символів.`,
  },

  validation: {
    firstNameRequired: "Введіть ім'я.",
    firstNameMin: "Ім'я повинно містити щонайменше 2 символи.",
    firstNameMax: "Ім'я не може містити більше ніж 50 символів.",
    lastNameRequired: "Введіть прізвище.",
    lastNameMin: "Прізвище повинно містити щонайменше 2 символи.",
    lastNameMax: "Прізвище не може містити більше ніж 50 символів.",
    currentPasswordRequired: "Введіть поточний пароль.",
    newPasswordRequired: "Введіть новий пароль.",
    confirmPasswordRequired: "Підтвердіть новий пароль.",
    passwordsDoNotMatch: "Паролі не співпадають.",
  },

  toast: {
    profileUpdated: "Особисті дані успішно оновлено.",
    passwordChanged: "Пароль успішно змінено.",
  },

  error: {
    profileNotFound: "Профіль користувача не знайдено.",
    incorrectCurrentPassword: "Поточний пароль неправильний.",
    passwordMustBeDifferent: "Новий пароль повинен відрізнятися від поточного.",
    passwordAlreadyUsed:
      "Не можна повторно використовувати раніше використаний пароль.",
    passwordResetExpired:
      "Термін дії тимчасового пароля закінчився. Зверніться до адміністратора.",
    generic: "Не вдалося виконати операцію. Спробуйте ще раз.",
  },

  common: {
    loading: "Завантаження...",
    cancel: "Скасувати",
  },
} as const;
